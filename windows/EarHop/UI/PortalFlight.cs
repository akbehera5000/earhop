using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using Point = System.Windows.Point;
using Brushes = System.Windows.Media.Brushes;

namespace EarHop.Win.UI;

internal static class PortalFlight
{
    internal static FrameworkElement Preview(string path, BitmapSource? thumbnail)
    {
        string ext = Path.GetExtension(path).TrimStart('.').ToUpperInvariant();
        if (ext.Length == 0 || ext.Length > 6) ext = "FILE";
        return new Border
        {
            Width = 76, Height = 58, Margin = new Thickness(0, 5, 0, 5),
            Background = Brushes.WhiteSmoke, BorderBrush = Brushes.LightSteelBlue,
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(5), Padding = new Thickness(3),
            IsHitTestVisible = false, RenderTransformOrigin = new Point(.5, .5),
            Child = thumbnail != null
                ? new System.Windows.Controls.Image { Source = thumbnail, Stretch = Stretch.Uniform }
                : new TextBlock { Text = ext, FontSize = 13, FontWeight = FontWeights.Bold,
                    Foreground = Brushes.MidnightBlue, VerticalAlignment = VerticalAlignment.Center,
                    HorizontalAlignment = System.Windows.HorizontalAlignment.Center }
        };
    }

    internal static void Attach(FrameworkElement tile, FrameworkElement ring, bool arrival)
    {
        // Measure after layout so long filenames, monitor scale and either screen edge work.
        if (arrival) tile.Opacity = 0;
        tile.Loaded += (_, _) =>
        {
            Point center = ring.TranslatePoint(new Point(ring.ActualWidth / 2, ring.ActualHeight / 2), tile);
            double dx = center.X - tile.ActualWidth / 2, dy = center.Y - tile.ActualHeight / 2;
            var scale = new ScaleTransform();
            var turn = new RotateTransform();
            var move = new TranslateTransform();
            tile.RenderTransform = new TransformGroup { Children = { scale, turn, move } };
            DoubleAnimationUsingKeyFrames x = new(), y = new(), angle = new(), size = new(), alpha = new();
            for (int i = 0; i <= 48; i++)
            {
                double t = i / 48.0;
                var pose = Sample(arrival ? 1 - t : t, dx, dy);
                var key = KeyTime.FromTimeSpan(TimeSpan.FromMilliseconds(800 * t));
                x.KeyFrames.Add(new LinearDoubleKeyFrame(pose.X, key));
                y.KeyFrames.Add(new LinearDoubleKeyFrame(pose.Y, key));
                angle.KeyFrames.Add(new LinearDoubleKeyFrame(pose.Angle, key));
                size.KeyFrames.Add(new LinearDoubleKeyFrame(pose.Scale, key));
                alpha.KeyFrames.Add(new LinearDoubleKeyFrame(pose.Opacity, key));
            }
            move.BeginAnimation(TranslateTransform.XProperty, x);
            move.BeginAnimation(TranslateTransform.YProperty, y);
            turn.BeginAnimation(RotateTransform.AngleProperty, angle);
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, size);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, size);
            tile.BeginAnimation(UIElement.OpacityProperty, alpha);
        };
    }

    internal static (double X, double Y, double Angle, double Scale, double Opacity) Sample(double t, double dx, double dy)
    {
        // Accelerate into the rim, then spiral around the throat as the remaining radius collapses.
        double p = t * t * (3 - 2 * t);
        double orbit = Math.Clamp((p - .53) / .47, 0, 1);
        double twist = 4.8 * orbit * orbit;
        double radius = 1 - p;
        return (dx * (1 - radius * Math.Cos(twist)),
            dy * p - 13 * Math.Sin(Math.PI * p) + Math.Abs(dx) * radius * Math.Sin(twist),
            Math.Sign(dx) * (24 * p + 245 * orbit * orbit),
            Math.Pow(radius, .82), Math.Min(1, radius * 14));
    }
}
