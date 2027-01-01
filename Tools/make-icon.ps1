# Draws the app icon: an easing curve between two keyframes. Run on Windows; the result is stored in the asset catalog.
param([string]$Out = "$PSScriptRoot\icon.png")
Add-Type -AssemblyName System.Drawing
function Rgb($r, $g, $b) { [Drawing.Color]::FromArgb($r, $g, $b) }
function Diamond($g, $x, $y, $s, $color) {
    $p = New-Object 'Drawing.PointF[]' 4
    $p[0] = New-Object Drawing.PointF $x, ($y - $s)
    $p[1] = New-Object Drawing.PointF ($x + $s), $y
    $p[2] = New-Object Drawing.PointF $x, ($y + $s)
    $p[3] = New-Object Drawing.PointF ($x - $s), $y
    $b = New-Object Drawing.SolidBrush $color
    $g.FillPolygon($b, $p)
}
$bmp = New-Object Drawing.Bitmap 1024, 1024, ([Drawing.Imaging.PixelFormat]::Format24bppRgb)
$g = [Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = 'AntiAlias'; $g.PixelOffsetMode = 'HighQuality'
$g.Clear((Rgb 22 24 27))
$grid = New-Object Drawing.Pen (Rgb 42 46 51), 6
foreach ($v in 256, 512, 768) { $g.DrawLine($grid, $v, 0, $v, 1024); $g.DrawLine($grid, 0, $v, 1024, $v) }
$curve = New-Object Drawing.Pen (Rgb 255 107 61), 66
$g.DrawBezier($curve, 212, 780, 620, 780, 404, 244, 812, 244)
$hand = New-Object Drawing.Pen (Rgb 233 234 235), 16
$g.DrawLine($hand, 212, 780, 520, 780); $g.DrawLine($hand, 812, 244, 504, 244)
$white = New-Object Drawing.SolidBrush (Rgb 233 234 235)
$g.FillEllipse($white, 486, 746, 68, 68); $g.FillEllipse($white, 470, 210, 68, 68)
foreach ($c in @(@(212, 780), @(812, 244))) { Diamond $g $c[0] $c[1] 118 (Rgb 22 24 27); Diamond $g $c[0] $c[1] 88 (Rgb 240 180 41) }
$g.Dispose()
$bmp.Save($Out, [Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
