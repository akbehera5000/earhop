using System.Buffers.Binary;
using System.Globalization;
using System.IO.Pipes;
using System.Security.Principal;
using Microsoft.Win32;

namespace EarHop.Win;

internal static class HeadsetLinkGate
{
    public static void Authorize(string profile, string nameFilter, CancellationToken stop)
    {
        using var settings = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\EarHop\HeadsetLinkGate");
        if (settings?.GetValue(profile == "buds" ? "GalaxyBuds" : "AirPods") is not long enrolled) return;

        if (!ulong.TryParse(BtAddress.Of(nameFilter), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out ulong selected) ||
            selected != (ulong)enrolled)
            throw new InvalidOperationException("The selected earbuds do not match the Windows link policy.");

        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop);
        deadline.CancelAfter(TimeSpan.FromSeconds(2));
        try { Request(selected, deadline.Token).GetAwaiter().GetResult(); }
        catch (Exception e) when (!stop.IsCancellationRequested && e is IOException or OperationCanceledException)
        {
            throw new InvalidOperationException("The Windows Bluetooth service did not authorize the handoff.", e);
        }
    }

    private static async Task Request(ulong address, CancellationToken stop)
    {
        using var pipe = new NamedPipeClientStream(".", "EarHop.HeadsetLink.v1", PipeDirection.InOut,
            PipeOptions.Asynchronous, TokenImpersonationLevel.Identification);
        await pipe.ConnectAsync(stop).ConfigureAwait(false);
        var request = new byte[12];
        "EHG1"u8.CopyTo(request);
        BinaryPrimitives.WriteUInt64LittleEndian(request.AsSpan(4), address);
        await pipe.WriteAsync(request, stop).ConfigureAwait(false);
        var reply = new byte[1];
        await pipe.ReadExactlyAsync(reply, stop).ConfigureAwait(false);
        if (reply[0] != 1) throw new InvalidOperationException("The Windows Bluetooth service refused the handoff.");
    }
}
