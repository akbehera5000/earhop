using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;

namespace EarHop.Win.UI;

// Both UI stacks sample the same seamless loop. Only render frames as needed on the tray thread.
internal static class Wormhole
{
    internal const int Frames = 48, StepMs = 40;
    private const int Size = 144;
    private static readonly Bitmap?[] tiles = new Bitmap[Frames];
    private static readonly BitmapSource?[] sources = new BitmapSource[Frames];

    internal static int Index(bool animate, bool outward = false)
    {
        int frame = animate ? (int)(Environment.TickCount64 / StepMs % Frames) : 0;
        return outward ? (Frames - frame) % Frames : frame;
    }

    internal static Bitmap Tile(int frame)
    {
        if (tiles[frame] is { } tile) return tile;
        var image = new Bitmap(Size, Size, PixelFormat.Format32bppPArgb);
        var data = image.LockBits(new Rectangle(0, 0, Size, Size), ImageLockMode.WriteOnly, image.PixelFormat);
        try { Marshal.Copy(Render(frame), 0, data.Scan0, Size * Size); }
        finally { image.UnlockBits(data); }
        return tiles[frame] = image;
    }

    internal static BitmapSource Source(int frame)
    {
        if (sources[frame] is { } source) return source;
        source = BitmapSource.Create(Size, Size, 96, 96, System.Windows.Media.PixelFormats.Pbgra32,
            null, Render(frame), Size * 4);
        source.Freeze();
        return sources[frame] = source;
    }

    private static double Glow(double distance) => 1 / (1 + distance * distance);
    private static int Channel(double value) => (int)Math.Clamp(value, 0, 255);

    // Logarithmic depth makes each wave contract and slow as it approaches the throat.
    private static int[] Render(int frame)
    {
        double time = Math.Tau * frame / Frames;
        var pixels = new int[Size * Size];
        for (int y = 0; y < Size; y++)
        for (int x = 0; x < Size; x++)
        {
            double u = (2 * x + 1 - Size) / (double)Size, v = (2 * y + 1 - Size) / (double)Size;
            double radius = Math.Sqrt(u * u + v * v);
            if (radius >= 1) continue;
            double angle = Math.Atan2(v, u);
            double depth = Math.Log(.77 / Math.Max(.01, radius));
            double swirl = angle + depth * 2.8 - time;
            double blue = .5 + .5 * Math.Cos(swirl * 2 + .6);
            double rim = radius - .77 - .018 * Math.Sin(3 * angle - time) - .012 * Math.Cos(7 * angle + time);
            double light = Glow(rim * 13);
            double white = Glow(rim * 54) * (.88 + .24 * Math.Cos(5 * angle - time * 2));
            double tunnel = Math.Clamp((radius - .13) * 5, 0, 1) * Math.Clamp((.84 - radius) * 10, 0, 1);
            double wave = 18 * depth - time * 3 + .65 * Math.Sin(swirl * 3);
            double bands = Glow(3.4 * Math.Sin(wave / 2));
            double spiral = Glow(3 * Math.Sin(swirl * 3 + .5 * Math.Cos(angle * 5 + time)));
            double energy = light + tunnel * (.09 + .52 * bands + .30 * spiral);
            int a = Channel(255 * Math.Clamp((1 - radius) * 5, 0, 1));
            int r = Channel(5 + (139 - 114 * blue) * energy + 196 * white);
            int g = Channel(4 + (53 + 147 * blue) * energy + 185 * white);
            int b = Channel(22 + 292 * energy + 150 * white);
            pixels[y * Size + x] = (a << 24) | (r * a / 255 << 16) | (g * a / 255 << 8) | b * a / 255;
        }
        return pixels;
    }
}
