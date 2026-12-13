using System.Buffers.Binary;
using System.IO.Pipes;
using System.Text;

namespace EarHop.Win;

/// <summary>Writes decoded microphone audio to the WPods capture endpoint.</summary>
sealed class AirPodsMicOutput(NamedPipeClientStream pipe) : IAsyncDisposable
{
    public static async Task<AirPodsMicOutput> Open(ulong address, string name, CancellationToken stop)
    {
        var connection = WPodsPipe.Open("WPods.Mic") ?? throw new IOException("The WPods microphone service is unavailable.");
        try
        {
            byte[] endpointName = Encoding.UTF8.GetBytes(name);
            byte[] announce = new byte[10 + endpointName.Length];
            announce[0] = 0x10;
            BinaryPrimitives.WriteUInt64LittleEndian(announce.AsSpan(1), address);
            endpointName.CopyTo(announce, 10);
            await connection.WriteAsync(announce, stop);
            Log.Write("windows audio: WPods virtual microphone registered");
            return new AirPodsMicOutput(connection);
        }
        catch { connection.Dispose(); throw; }
    }

    public async ValueTask<bool> ReadCaptureState(CancellationToken stop)
    {
        byte[] state = new byte[2];
        int count = await pipe.ReadAsync(state, stop).ConfigureAwait(false);
        if (count == 0) throw new IOException("WPods microphone service closed the pipe.");
        if (count != 2 || !pipe.IsMessageComplete || state[0] != 0x12)
            throw new IOException("Unexpected WPods microphone status packet.");
        return state[1] == 1;
    }

    public ValueTask Write(byte[] message, CancellationToken stop) => pipe.WriteAsync(message, stop);

    public ValueTask DisposeAsync() => pipe.DisposeAsync();
}
