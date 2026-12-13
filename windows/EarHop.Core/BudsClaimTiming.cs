namespace EarHop;

/// <summary>Times the Windows-only Galaxy Buds stereo route after the initial native connect request.</summary>
public static class BudsClaimTiming
{
    public static bool PrepareSerial(TimeSpan elapsed, bool nativeAccepted, bool serialStarted) =>
        !serialStarted && (!nativeAccepted || elapsed >= TimeSpan.FromMilliseconds(1500));

    public static bool RetryNative(TimeSpan elapsed, bool nativeAccepted, bool serialFinished, bool serialOpened, bool retried) =>
        !retried && (serialFinished
            ? (!nativeAccepted || (!serialOpened && elapsed >= TimeSpan.FromSeconds(4)))
            : elapsed >= TimeSpan.FromSeconds(7) && !nativeAccepted);

    public static TimeSpan Deadline(bool nativeAccepted, bool serialOpened) =>
        TimeSpan.FromSeconds(nativeAccepted || serialOpened ? 26 : 10);
}
