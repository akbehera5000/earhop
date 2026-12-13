using FFmpeg.AutoGen;
using System.Runtime.InteropServices;

namespace EarHop.Win;

/// <summary>Decodes AirPods Pro 2 AAC-ELD access units with FFmpeg 7.1.</summary>
sealed unsafe class AirPodsMicDecoder : IDisposable
{
    private static readonly string WPodsDirectory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "WPods");
    private static string? FindLibrary(string file) =>
        File.Exists(Path.Combine(WPodsDirectory, file)) ? Path.Combine(WPodsDirectory, file) : null;
    public static string? NoiseReductionLibrary => FindLibrary("rnnoise.dll");
    public static string? DecoderDirectory =>
        new[] { "avcodec-61.dll", "avutil-59.dll", "swresample-5.dll" }.All(file => FindLibrary(file) != null)
            ? WPodsDirectory : null;
    private AVCodecContext* codec;
    private AVPacket* packet;
    private AVFrame* frame;
    private SwrContext* resampler;
    private readonly float[] samples = new float[1920];

    public AirPodsMicDecoder()
    {
        string directory = DecoderDirectory ?? throw new InvalidOperationException("FFmpeg 7.1 shared libraries are missing.");
        ffmpeg.RootPath = directory;
        try
        {
            var implementation = ffmpeg.avcodec_find_decoder(AVCodecID.AV_CODEC_ID_AAC);
            if (implementation == null) throw new InvalidOperationException("AAC decoder is unavailable.");
            codec = ffmpeg.avcodec_alloc_context3(implementation);
            packet = ffmpeg.av_packet_alloc();
            frame = ffmpeg.av_frame_alloc();
            if (codec == null || packet == null || frame == null) throw new InvalidOperationException("Could not allocate the AirPods microphone decoder.");
            ReadOnlySpan<byte> config = [0xF8, 0xE6, 0x30, 0];
            codec->extradata = (byte*)ffmpeg.av_mallocz((ulong)(config.Length + ffmpeg.AV_INPUT_BUFFER_PADDING_SIZE));
            if (codec->extradata == null) throw new InvalidOperationException("Could not allocate AAC configuration.");
            config.CopyTo(new Span<byte>(codec->extradata, config.Length));
            codec->extradata_size = config.Length;
            codec->sample_rate = 48000;
            if (ffmpeg.avcodec_open2(codec, implementation, null) < 0)
                throw new InvalidOperationException("Could not initialize AAC-ELD decoding.");
            Log.Write("windows audio: using WPods' FFmpeg runtime");
        }
        catch { Dispose(); throw; }
    }

    public Span<float> Decode(ReadOnlySpan<byte> data)
    {
        ffmpeg.av_packet_unref(packet);
        if (ffmpeg.av_new_packet(packet, data.Length) < 0) return [];
        data.CopyTo(new Span<byte>(packet->data, data.Length));
        if (ffmpeg.avcodec_send_packet(codec, packet) < 0 || ffmpeg.avcodec_receive_frame(codec, frame) < 0) return [];
        try
        {
            if (resampler == null)
            {
                AVChannelLayout mono = default;
                ffmpeg.av_channel_layout_default(&mono, 1);
                SwrContext* swr = null;
                int error = ffmpeg.swr_alloc_set_opts2(&swr, &mono, AVSampleFormat.AV_SAMPLE_FMT_FLT, 48000,
                    &frame->ch_layout, (AVSampleFormat)frame->format, 64000, 0, null);
                ffmpeg.av_channel_layout_uninit(&mono);
                if (error < 0 || ffmpeg.swr_init(swr) < 0) { ffmpeg.swr_free(&swr); return []; }
                resampler = swr;
            }
            fixed (float* destination = samples)
            {
                byte* output = (byte*)destination;
                int count = ffmpeg.swr_convert(resampler, &output, samples.Length, frame->extended_data, frame->nb_samples);
                return samples.AsSpan(0, Math.Max(0, count));
            }
        }
        finally { ffmpeg.av_frame_unref(frame); }
    }

    public void Dispose()
    {
        var r = resampler; var f = frame; var p = packet; var c = codec;
        resampler = null; frame = null; packet = null; codec = null;
        if (r != null) ffmpeg.swr_free(&r);
        if (f != null) ffmpeg.av_frame_free(&f);
        if (p != null) ffmpeg.av_packet_free(&p);
        if (c != null) ffmpeg.avcodec_free_context(&c);
    }
}

sealed unsafe class NoiseReduction : IDisposable
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr Create(IntPtr model);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate float Process(IntPtr state, float* output, float* input);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void Destroy(IntPtr state);
    private readonly IntPtr library;
    private readonly IntPtr state;
    private readonly Process process;
    private readonly Destroy destroy;
    private readonly float[] native = new float[480];

    public NoiseReduction()
    {
        library = NativeLibrary.Load(AirPodsMicDecoder.NoiseReductionLibrary ?? throw new DllNotFoundException("RNNoise is unavailable."));
        try
        {
            var create = NativeFunction<Create>("rnnoise_create");
            process = NativeFunction<Process>("rnnoise_process_frame");
            destroy = NativeFunction<Destroy>("rnnoise_destroy");
            state = create(IntPtr.Zero);
            if (state == IntPtr.Zero) throw new InvalidOperationException("RNNoise could not start.");
        }
        catch { NativeLibrary.Free(library); throw; }
    }

    private T NativeFunction<T>(string name) where T : Delegate =>
        Marshal.GetDelegateForFunctionPointer<T>(NativeLibrary.GetExport(library, name));

    public void Apply(Span<float> samples)
    {
        for (int i = 0; i < native.Length; i++) native[i] = samples[i] * 32768;
        fixed (float* data = native) process(state, data, data);
        for (int i = 0; i < native.Length; i++) samples[i] = native[i] / 32768;
    }

    public void Dispose() { destroy(state); NativeLibrary.Free(library); }
}
