//! Scan correction in safe Rust, with no dependencies (feasibility, PW-016).
//!
//! Turns a photo of a page into a flat, upright, high-contrast page image:
//!
//! 1. [`find_page`]: the page is the largest bright region (Otsu threshold on
//!    a downscaled, smoothed copy); its corners are the region's extreme
//!    points along the two diagonals.
//! 2. [`rectify`]: the perspective is undone with a homography from the four
//!    corners to a rectangle, sampling bilinearly.
//! 3. [`skew_angle`] and [`rotate`]: the remaining tilt is the angle whose
//!    projection profile of dark pixels is sharpest (text lines line up).
//! 4. [`enhance`]: uneven lighting is removed by dividing by an estimate of
//!    the paper's brightness, then the contrast is stretched.
//!
//! [`correct`] runs all four. Every step works on 8-bit grey pixels, is
//! linear in the image size, and allocates at most a few image-sized
//! buffers; images are bounded by [`MAX_PIXELS`] before any work.

use std::fmt;

/// The most pixels an input or output image may have: an A4 page at 600 dpi
/// is about 35 million.
pub const MAX_PIXELS: u64 = 50_000_000;

/// The side length detection works at; corners are scaled back up.
const DETECT_SIDE: u32 = 640;

/// How much brighter, on average, the page must be than the rest of the
/// frame, in grey levels.
const MIN_CONTRAST: u64 = 25;

/// The side length skew estimation works at.
const SKEW_SIDE: u32 = 1200;

/// Why a step failed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ScanError {
    /// The pixels do not match the size, or the image is empty.
    InvalidImage,
    /// The image, or the page it would produce, exceeds [`MAX_PIXELS`].
    TooLarge,
    /// No page-shaped bright region was found.
    NoPage,
}

impl fmt::Display for ScanError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::InvalidImage => "not a valid image",
            Self::TooLarge => "the image is too large",
            Self::NoPage => "no page was found",
        })
    }
}

impl std::error::Error for ScanError {}

/// An 8-bit greyscale image, rows top to bottom.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Gray {
    width: u32,
    height: u32,
    data: Vec<u8>,
}

impl Gray {
    /// An image from `width * height` grey pixels.
    ///
    /// # Errors
    ///
    /// [`ScanError::TooLarge`] past [`MAX_PIXELS`]; [`ScanError::InvalidImage`]
    /// if empty or if `data` has another length.
    pub fn new(width: u32, height: u32, data: Vec<u8>) -> Result<Self, ScanError> {
        let count = u64::from(width) * u64::from(height);
        if count > MAX_PIXELS {
            return Err(ScanError::TooLarge);
        }
        if count == 0 || u64::try_from(data.len()).ok() != Some(count) {
            return Err(ScanError::InvalidImage);
        }
        Ok(Self {
            width,
            height,
            data,
        })
    }

    /// A blank image of one shade.
    fn filled(width: u32, height: u32, value: u8) -> Self {
        Self {
            width,
            height,
            data: vec![value; (width as usize) * (height as usize)],
        }
    }

    /// Width in pixels.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// Height in pixels.
    pub fn height(&self) -> u32 {
        self.height
    }

    /// The pixels, rows top to bottom.
    pub fn pixels(&self) -> &[u8] {
        &self.data
    }

    fn at(&self, x: u32, y: u32) -> u8 {
        self.data
            .get((y as usize) * (self.width as usize) + x as usize)
            .copied()
            .unwrap_or(u8::MAX)
    }

    fn set(&mut self, x: u32, y: u32, value: u8) {
        let index = (y as usize) * (self.width as usize) + x as usize;
        if let Some(pixel) = self.data.get_mut(index) {
            *pixel = value;
        }
    }

    /// Bilinear sample at a real position; outside the image is white.
    fn sample(&self, x: f64, y: f64) -> u8 {
        let (max_x, max_y) = (f64::from(self.width - 1), f64::from(self.height - 1));
        if !(x >= 0.0 && y >= 0.0 && x <= max_x && y <= max_y) {
            return u8::MAX;
        }
        // In range, so the casts cannot truncate past the image.
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        let (x0, y0) = (x.floor() as u32, y.floor() as u32);
        let (x1, y1) = ((x0 + 1).min(self.width - 1), (y0 + 1).min(self.height - 1));
        let (fx, fy) = (x - f64::from(x0), y - f64::from(y0));
        let top = f64::from(self.at(x0, y0)) * (1.0 - fx) + f64::from(self.at(x1, y0)) * fx;
        let bottom = f64::from(self.at(x0, y1)) * (1.0 - fx) + f64::from(self.at(x1, y1)) * fx;
        to_u8(top * (1.0 - fy) + bottom * fy)
    }

    /// A copy whose longer side is at most `side`, averaging blocks, and the
    /// factor from the copy's coordinates back to this image's.
    fn downscaled(&self, side: u32) -> (Self, f64) {
        let factor = self.width.max(self.height).div_ceil(side).max(1);
        if factor == 1 {
            return (self.clone(), 1.0);
        }
        let (width, height) = ((self.width / factor).max(1), (self.height / factor).max(1));
        let mut out = Self::filled(width, height, 0);
        let area = factor * factor;
        for y in 0..height {
            for x in 0..width {
                let mut sum = 0_u32;
                for dy in 0..factor {
                    for dx in 0..factor {
                        sum += u32::from(self.at(x * factor + dx, y * factor + dy));
                    }
                }
                out.set(x, y, u8::try_from(sum / area).unwrap_or(u8::MAX));
            }
        }
        (out, f64::from(factor))
    }

    /// A 3 x 3 box blur.
    fn blurred(&self) -> Self {
        let mut out = self.clone();
        for y in 0..self.height {
            for x in 0..self.width {
                let (mut sum, mut count) = (0_u32, 0_u32);
                for ny in y.saturating_sub(1)..=(y + 1).min(self.height - 1) {
                    for nx in x.saturating_sub(1)..=(x + 1).min(self.width - 1) {
                        sum += u32::from(self.at(nx, ny));
                        count += 1;
                    }
                }
                out.set(x, y, u8::try_from(sum / count).unwrap_or(u8::MAX));
            }
        }
        out
    }
}

fn to_u8(value: f64) -> u8 {
    // Clamped first, so the cast is exact.
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let byte = value.round().clamp(0.0, 255.0) as u8;
    byte
}

fn histogram(image: &Gray) -> [u64; 256] {
    let mut histogram = [0_u64; 256];
    for &pixel in &image.data {
        if let Some(bin) = histogram.get_mut(usize::from(pixel)) {
            *bin += 1;
        }
    }
    histogram
}

/// Otsu's threshold for a histogram: the level that best separates two
/// classes. Pixels above it are the brighter class.
fn otsu(histogram: &[u64; 256]) -> u8 {
    let total: u64 = histogram.iter().sum();
    let weighted: f64 = (0_u8..=255)
        .zip(histogram.iter())
        .map(|(level, &count)| f64::from(level) * count as f64)
        .sum();
    let (mut below, mut below_sum, mut best, mut best_level) = (0_u64, 0.0, -1.0, 0_u8);
    for (level, &count) in (0_u8..=255).zip(histogram.iter()) {
        below += count;
        below_sum += f64::from(level) * count as f64;
        if below == 0 || below == total {
            continue;
        }
        let (w0, w1) = (below as f64, (total - below) as f64);
        let (m0, m1) = (below_sum / w0, (weighted - below_sum) / w1);
        let between = w0 * w1 * (m0 - m1) * (m0 - m1);
        if between > best {
            best = between;
            best_level = level;
        }
    }
    best_level
}

/// A point in image coordinates.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Point {
    /// Horizontal, from the left edge.
    pub x: f64,
    /// Vertical, from the top edge.
    pub y: f64,
}

/// A page's corners: top left, top right, bottom right, bottom left.
pub type Quad = [Point; 4];

/// The largest 4-connected run of `true` in a `width`-wide mask, as one flag
/// per pixel.
fn largest_region(mask: &[bool], width: usize) -> (Vec<bool>, usize) {
    let height = mask.len() / width.max(1);
    let mut label = vec![0_u32; mask.len()];
    let (mut best_label, mut best_size, mut next) = (0_u32, 0_usize, 0_u32);
    let mut stack = Vec::new();
    for start in 0..mask.len() {
        if !mask.get(start).copied().unwrap_or(false) || label.get(start) != Some(&0) {
            continue;
        }
        next += 1;
        let mut size = 0;
        if let Some(slot) = label.get_mut(start) {
            *slot = next;
        }
        stack.push(start);
        while let Some(index) = stack.pop() {
            size += 1;
            let (x, y) = (index % width, index / width);
            let neighbours = [
                (x > 0).then(|| index - 1),
                (x + 1 < width).then(|| index + 1),
                (y > 0).then(|| index - width),
                (y + 1 < height).then(|| index + width),
            ];
            for neighbour in neighbours.into_iter().flatten() {
                if mask.get(neighbour).copied().unwrap_or(false) && label.get(neighbour) == Some(&0)
                {
                    if let Some(slot) = label.get_mut(neighbour) {
                        *slot = next;
                    }
                    stack.push(neighbour);
                }
            }
        }
        if size > best_size {
            (best_size, best_label) = (size, next);
        }
    }
    (
        label.iter().map(|&l| l == best_label && l != 0).collect(),
        best_size,
    )
}

/// Finds the page: the largest bright region, which must cover at least a
/// tenth of the image.
///
/// # Errors
///
/// [`ScanError::NoPage`] if there is none.
pub fn find_page(image: &Gray) -> Result<Quad, ScanError> {
    let (small, factor) = image.downscaled(DETECT_SIDE);
    let small = small.blurred().blurred();
    let threshold = otsu(&histogram(&small));
    let width = small.width as usize;
    let bright: Vec<bool> = small.data.iter().map(|&pixel| pixel > threshold).collect();
    let (page, size) = largest_region(&bright, width);
    if size * 10 < bright.len() {
        return Err(ScanError::NoPage);
    }
    // The page must stand out from everything else in the frame (the
    // background, or the text on a page that fills it).
    let (mut inside, mut outside, mut outside_count) = (0_u64, 0_u64, 0_u64);
    for (&pixel, &on_page) in small.data.iter().zip(&page) {
        if on_page {
            inside += u64::from(pixel);
        } else {
            outside += u64::from(pixel);
            outside_count += 1;
        }
    }
    let size_u64 = u64::try_from(size).unwrap_or(u64::MAX);
    if outside_count == 0 || inside / size_u64 < outside / outside_count + MIN_CONTRAST {
        return Err(ScanError::NoPage);
    }
    // Extreme points along the diagonals: top left has the smallest x + y,
    // bottom right the largest; top right has the largest x - y, bottom left
    // the smallest.
    let (mut tl, mut br, mut tr, mut bl) = (
        (f64::MAX, 0.0, 0.0),
        (f64::MIN, 0.0, 0.0),
        (f64::MIN, 0.0, 0.0),
        (f64::MAX, 0.0, 0.0),
    );
    for (index, _) in page.iter().enumerate().filter(|(_, &inside)| inside) {
        let (x, y) = ((index % width) as f64, (index / width) as f64);
        let (sum, difference) = (x + y, x - y);
        if sum < tl.0 {
            tl = (sum, x, y);
        }
        if sum > br.0 {
            br = (sum, x, y);
        }
        if difference > tr.0 {
            tr = (difference, x, y);
        }
        if difference < bl.0 {
            bl = (difference, x, y);
        }
    }
    let to_full = |(_, x, y): (f64, f64, f64)| Point {
        x: (x + 0.5) * factor,
        y: (y + 0.5) * factor,
    };
    let quad = [to_full(tl), to_full(tr), to_full(br), to_full(bl)];
    if area(&quad) < f64::from(image.width) * f64::from(image.height) / 10.0 {
        return Err(ScanError::NoPage);
    }
    Ok(quad)
}

/// The area of a quadrilateral (shoelace formula).
fn area(quad: &Quad) -> f64 {
    let mut sum = 0.0;
    for (i, a) in quad.iter().enumerate() {
        let b = quad.get((i + 1) % 4).copied().unwrap_or(*a);
        sum += a.x * b.y - b.x * a.y;
    }
    sum.abs() / 2.0
}

fn distance(a: Point, b: Point) -> f64 {
    (a.x - b.x).hypot(a.y - b.y)
}

/// Solves `matrix * x = rhs` for 8 unknowns by Gauss-Jordan elimination with
/// partial pivoting; `None` if singular.
#[allow(
    clippy::indexing_slicing,
    clippy::needless_range_loop,
    reason = "elimination on fixed 8 x 8 arrays reads clearest by index; indices < 8"
)]
fn solve8(mut matrix: [[f64; 8]; 8], mut rhs: [f64; 8]) -> Option<[f64; 8]> {
    for column in 0..8 {
        let pivot = (column..8)
            .max_by(|&a, &b| matrix[a][column].abs().total_cmp(&matrix[b][column].abs()))?;
        if matrix[pivot][column].abs() < 1e-12 {
            return None;
        }
        matrix.swap(column, pivot);
        rhs.swap(column, pivot);
        for row in 0..8 {
            if row != column {
                let factor = matrix[row][column] / matrix[column][column];
                for k in column..8 {
                    matrix[row][k] -= factor * matrix[column][k];
                }
                rhs[row] -= factor * rhs[column];
            }
        }
    }
    let mut x = [0.0; 8];
    for i in 0..8 {
        x[i] = rhs[i] / matrix[i][i];
    }
    Some(x)
}

/// The homography taking `from[i]` to `to[i]`, as `[h0..h7]` with h8 = 1.
#[allow(clippy::indexing_slicing, reason = "fixed arrays, indices < 8")]
fn homography(from: &Quad, to: &Quad) -> Option<[f64; 8]> {
    let mut matrix = [[0.0; 8]; 8];
    let mut rhs = [0.0; 8];
    for (i, (p, q)) in from.iter().zip(to).enumerate() {
        matrix[2 * i] = [p.x, p.y, 1.0, 0.0, 0.0, 0.0, -q.x * p.x, -q.x * p.y];
        matrix[2 * i + 1] = [0.0, 0.0, 0.0, p.x, p.y, 1.0, -q.y * p.x, -q.y * p.y];
        rhs[2 * i] = q.x;
        rhs[2 * i + 1] = q.y;
    }
    solve8(matrix, rhs)
}

/// Applies a homography from [`homography`] to a point.
fn apply(h: &[f64; 8], x: f64, y: f64) -> (f64, f64) {
    let [h0, h1, h2, h3, h4, h5, h6, h7] = *h;
    let d = h6 * x + h7 * y + 1.0;
    ((h0 * x + h1 * y + h2) / d, (h3 * x + h4 * y + h5) / d)
}

/// Undoes the perspective: maps `quad` in `image` to an upright rectangle as
/// wide as its longer horizontal edge and as tall as its longer vertical one.
///
/// # Errors
///
/// [`ScanError::TooLarge`] if the result would exceed [`MAX_PIXELS`];
/// [`ScanError::NoPage`] if the corners are degenerate.
pub fn rectify(image: &Gray, quad: &Quad) -> Result<Gray, ScanError> {
    let [tl, tr, br, bl] = *quad;
    let width = distance(tl, tr).max(distance(bl, br)).round();
    let height = distance(tl, bl).max(distance(tr, br)).round();
    if !(width >= 2.0 && height >= 2.0) {
        return Err(ScanError::NoPage);
    }
    if width * height > MAX_PIXELS as f64 {
        return Err(ScanError::TooLarge);
    }
    // Bounded by MAX_PIXELS above.
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let (w, h) = (width as u32, height as u32);
    let rectangle = [
        Point { x: 0.0, y: 0.0 },
        Point {
            x: width - 1.0,
            y: 0.0,
        },
        Point {
            x: width - 1.0,
            y: height - 1.0,
        },
        Point {
            x: 0.0,
            y: height - 1.0,
        },
    ];
    // From each output pixel back to the photo.
    let back = homography(&rectangle, quad).ok_or(ScanError::NoPage)?;
    let mut out = Gray::filled(w, h, u8::MAX);
    for y in 0..h {
        for x in 0..w {
            let (sx, sy) = apply(&back, f64::from(x), f64::from(y));
            out.set(x, y, image.sample(sx, sy));
        }
    }
    Ok(out)
}

/// The tilt of the text, in degrees within ±`range`: the angle at which dark
/// pixels fall into the fewest, fullest rows. Positive means the text runs
/// down to the right; [`rotate`] by the same angle straightens it.
pub fn skew_angle(image: &Gray, range: f64) -> f64 {
    let (small, _) = image.downscaled(SKEW_SIDE);
    let threshold = otsu(&histogram(&small));
    let dark: Vec<(f64, f64)> = (0..small.height)
        .flat_map(|y| (0..small.width).map(move |x| (x, y)))
        .filter(|&(x, y)| small.at(x, y) <= threshold)
        .map(|(x, y)| (f64::from(x), f64::from(y)))
        .collect();
    if dark.is_empty() || dark.len() * 2 > small.data.len() {
        return 0.0;
    }
    let side = small.width.max(small.height);
    let rows = side as usize * 3;
    let offset = f64::from(side);
    let score = |degrees: f64| {
        let (sin, cos) = degrees.to_radians().sin_cos();
        let mut bins = vec![0_u64; rows];
        for &(x, y) in &dark {
            // The pixel's row once the text is turned level.
            let row = (y * cos - x * sin + offset).round();
            if row >= 0.0 {
                // Bounded by `rows` through `get_mut`.
                #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
                if let Some(bin) = bins.get_mut(row as usize) {
                    *bin += 1;
                }
            }
        }
        bins.iter()
            .map(|&count| (count * count) as f64)
            .sum::<f64>()
    };
    let search = |from: f64, to: f64, step: f64| {
        let (mut best, mut best_angle, mut angle) = (f64::MIN, 0.0, from);
        while angle <= to + 1e-9 {
            let value = score(angle);
            if value > best {
                (best, best_angle) = (value, angle);
            }
            angle += step;
        }
        best_angle
    };
    let coarse = search(-range, range, 0.5);
    search(coarse - 0.5, coarse + 0.5, 0.05)
}

/// Turns `image` by `degrees` about its centre, keeping its size; positive
/// turns text that runs down to the right back to level. Uncovered areas
/// are white.
pub fn rotate(image: &Gray, degrees: f64) -> Gray {
    if degrees.abs() < 1e-3 {
        return image.clone();
    }
    let (sin, cos) = degrees.to_radians().sin_cos();
    let (cx, cy) = (
        f64::from(image.width - 1) / 2.0,
        f64::from(image.height - 1) / 2.0,
    );
    let mut out = Gray::filled(image.width, image.height, u8::MAX);
    for y in 0..image.height {
        for x in 0..image.width {
            let (dx, dy) = (f64::from(x) - cx, f64::from(y) - cy);
            // Where output pixel (x, y) comes from in the tilted image.
            let sx = cos * dx - sin * dy + cx;
            let sy = sin * dx + cos * dy + cy;
            out.set(x, y, image.sample(sx, sy));
        }
    }
    out
}

/// Removes uneven lighting and stretches contrast: each pixel is divided by
/// the paper's local brightness (the brightest pixel in its 32 x 32 block,
/// smoothed), then the darkest 1 % becomes black and paper white.
pub fn enhance(image: &Gray) -> Gray {
    const BLOCK: u32 = 32;
    let (bw, bh) = (image.width.div_ceil(BLOCK), image.height.div_ceil(BLOCK));
    let mut paper = Gray::filled(bw, bh, 0);
    for by in 0..bh {
        for bx in 0..bw {
            let mut brightest = 0;
            for y in by * BLOCK..((by + 1) * BLOCK).min(image.height) {
                for x in bx * BLOCK..((bx + 1) * BLOCK).min(image.width) {
                    brightest = brightest.max(image.at(x, y));
                }
            }
            paper.set(bx, by, brightest);
        }
    }
    let paper = paper.blurred();
    let scale = f64::from(BLOCK);
    let mut out = Gray::filled(image.width, image.height, u8::MAX);
    for y in 0..image.height {
        for x in 0..image.width {
            let background = paper
                .sample(
                    ((f64::from(x) + 0.5) / scale - 0.5).max(0.0),
                    ((f64::from(y) + 0.5) / scale - 0.5).max(0.0),
                )
                .max(1);
            let value = f64::from(image.at(x, y)) * 255.0 / f64::from(background);
            out.set(x, y, to_u8(value));
        }
    }
    // Stretch: the 1st percentile becomes black.
    let counts = histogram(&out);
    let total: u64 = counts.iter().sum();
    let (mut seen, mut low) = (0, 0_u8);
    for (level, &count) in (0_u8..=255).zip(counts.iter()) {
        seen += count;
        if seen * 100 >= total {
            low = level;
            break;
        }
    }
    if low < 200 {
        let span = f64::from(255 - low);
        for pixel in &mut out.data {
            *pixel = to_u8((f64::from(*pixel) - f64::from(low)) * 255.0 / span);
        }
    }
    out
}

/// What [`correct`] found and made.
#[derive(Clone, Debug)]
pub struct Corrected {
    /// The flat, upright, enhanced page.
    pub page: Gray,
    /// Where the page was in the photo.
    pub corners: Quad,
    /// The tilt removed after rectifying, in degrees.
    pub skew: f64,
}

/// Finds the page, undoes the perspective, removes the remaining tilt (up to
/// 10 degrees) and evens out the lighting.
///
/// # Errors
///
/// As [`find_page`] and [`rectify`].
pub fn correct(photo: &Gray) -> Result<Corrected, ScanError> {
    let corners = find_page(photo)?;
    let flat = rectify(photo, &corners)?;
    let skew = skew_angle(&flat, 10.0);
    let upright = rotate(&flat, skew);
    Ok(Corrected {
        page: enhance(&upright),
        corners,
        skew,
    })
}

/// Places an upright `page` into a `width` x `height` photo of a
/// `background` shade, with the page's corners at `corners`: the inverse of
/// [`rectify`], for making test photos with known corners.
///
/// # Errors
///
/// [`ScanError::TooLarge`] past [`MAX_PIXELS`]; [`ScanError::NoPage`] for
/// degenerate corners.
pub fn project(
    page: &Gray,
    corners: &Quad,
    width: u32,
    height: u32,
    background: u8,
) -> Result<Gray, ScanError> {
    if u64::from(width) * u64::from(height) > MAX_PIXELS || width == 0 || height == 0 {
        return Err(ScanError::TooLarge);
    }
    let (pw, ph) = (f64::from(page.width - 1), f64::from(page.height - 1));
    let rectangle = [
        Point { x: 0.0, y: 0.0 },
        Point { x: pw, y: 0.0 },
        Point { x: pw, y: ph },
        Point { x: 0.0, y: ph },
    ];
    // From each photo pixel back to the page.
    let back = homography(corners, &rectangle).ok_or(ScanError::NoPage)?;
    let mut out = Gray::filled(width, height, background);
    for y in 0..height {
        for x in 0..width {
            let (sx, sy) = apply(&back, f64::from(x), f64::from(y));
            if sx >= 0.0 && sy >= 0.0 && sx <= pw && sy <= ph {
                out.set(x, y, page.sample(sx, sy));
            }
        }
    }
    Ok(out)
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    /// White paper with dark horizontal bars, like lines of text.
    fn page(width: u32, height: u32) -> Gray {
        let mut page = Gray::filled(width, height, 240);
        for y in height / 10..height * 9 / 10 {
            if (y / 10) % 3 == 1 {
                for x in width / 10..width * 9 / 10 {
                    page.set(x, y, 20);
                }
            }
        }
        page
    }

    #[test]
    fn otsu_separates_two_levels() {
        let mut counts = [0_u64; 256];
        counts[40] = 100;
        counts[200] = 300;
        let level = otsu(&counts);
        assert!((40..200).contains(&level), "{level}");
    }

    #[test]
    fn a_projected_page_is_found_and_flattened_back() {
        let flat = page(400, 560);
        let corners = [
            Point { x: 130.0, y: 90.0 },
            Point { x: 560.0, y: 140.0 },
            Point { x: 610.0, y: 700.0 },
            Point { x: 80.0, y: 650.0 },
        ];
        let photo = project(&flat, &corners, 720, 800, 60).unwrap();
        let found = find_page(&photo).unwrap();
        for (a, b) in found.iter().zip(&corners) {
            assert!(distance(*a, *b) < 6.0, "{a:?} vs {b:?}");
        }
        let back = rectify(&photo, &found).unwrap();
        assert!(
            (i64::from(back.width()) - 530).abs() < 20,
            "{}",
            back.width()
        );
    }

    #[test]
    fn skew_is_measured_and_removed() {
        let flat = page(600, 600);
        for degrees in [-7.0, -2.5, 0.0, 3.0] {
            // Tilting by -d makes text that rotate(d) straightens.
            let tilted = rotate(&flat, -degrees);
            let found = skew_angle(&tilted, 10.0);
            assert!((found - degrees).abs() < 0.3, "{degrees}: {found}");
            let level = rotate(&tilted, found);
            assert!(skew_angle(&level, 10.0).abs() < 0.3);
        }
    }

    #[test]
    fn enhancement_flattens_a_lighting_gradient() {
        let mut shaded = page(256, 256);
        for y in 0..256 {
            for x in 0..256 {
                let lit = f64::from(shaded.at(x, y)) * (0.45 + 0.55 * f64::from(x) / 255.0);
                shaded.set(x, y, to_u8(lit));
            }
        }
        let even = enhance(&shaded);
        // Paper on the dark side and on the bright side ends up alike.
        let (left, right) = (even.at(3, 3), even.at(252, 3));
        // (The gradient here is extreme, 55 % across the image; the block
        // estimate lags it by a few levels at the very edge.)
        assert!(left > 200 && right > 220, "{left} {right}");
        // Text stays dark everywhere.
        let (dark_left, dark_right) = (even.at(40, 45), even.at(220, 45));
        assert!(
            dark_left < 90 && dark_right < 90,
            "{dark_left} {dark_right}"
        );
    }

    #[test]
    fn no_page_and_bad_sizes_are_reported() {
        let dark = Gray::filled(300, 300, 30);
        assert_eq!(find_page(&dark).unwrap_err(), ScanError::NoPage);
        assert_eq!(
            Gray::new(3, 3, vec![0; 8]).unwrap_err(),
            ScanError::InvalidImage
        );
        assert_eq!(
            Gray::new(10_000, 10_000, Vec::new()).unwrap_err(),
            ScanError::TooLarge
        );
    }
}
