import Foundation

/// Where the 4x5 frame sits inside the camera's crop, along each axis: 0 at the left (or top) edge, 1 at the right
/// (or bottom), 0.5 centred. The frame fills the area along one axis, so only the other one has room to move.
/// Measured on the unrotated picture, which runs the same way as the sensor.
public struct CropPosition: Equatable, Sendable {
    public var x: Double, y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0), 1); self.y = min(max(y, 0), 1)
    }

    public static let centred = CropPosition(x: 0.5, y: 0.5)
}

/// Which crop a delivered photo's sidecar records, decided at the shutter press.
public enum CropChoice: Equatable, Sendable {
    /// The camera's own aspect-ratio crop (e.g. 4:3), or none when the camera records the whole sensor.
    case camera
    /// The viewfinder's 4x5 frame: the largest 5:4 rectangle inside the camera's crop, placed at `position`.
    case fourByFive(CropPosition)

    /// The 4x5 frame, centred.
    public static let fourByFiveCentred = CropChoice.fourByFive(.centred)
}

/// A crop as Camera Raw and Lightroom store it (`crs:CropTop` and so on): fractions 0...1 of the raw image's
/// default crop area, measured on the sensor, before the photo's orientation is applied. Checked in Camera Raw
/// on a DNG converted by dnglab from an A7R V ARW tagged "Rotate 90 CW" (2026-12-02): a crop of the left half
/// showed as the top half of the picture.
public struct RawCrop: Equatable, Sendable {
    public var top: Double, left: Double, bottom: Double, right: Double

    public init(top: Double, left: Double, bottom: Double, right: Double) {
        self.top = top; self.left = left; self.bottom = bottom; self.right = right
    }
}

/// The parts of a raw file's layout the crop needs, in sensor pixels: the default crop area (what a DNG shows
/// uncropped) and, when the camera is set to another aspect ratio, the camera's crop (Sony's SonyCropTopLeft and
/// SonyCropSize; both are measured from the same origin as DefaultCropOrigin).
public struct RawGeometry: Equatable, Sendable {
    public var defaultCrop: CGRect
    public var cameraCrop: CGRect?

    public init(defaultCrop: CGRect, cameraCrop: CGRect? = nil) {
        self.defaultCrop = defaultCrop
        self.cameraCrop = cameraCrop
    }

    /// Parses ExifTool's `-n` output of DefaultCropOrigin, DefaultCropSize, SonyCropTopLeft and SonyCropSize,
    /// each "x y", with "-" for a missing tag. Nil without a usable default crop.
    public init?(defaultOrigin: String, defaultSize: String, cameraOrigin: String, cameraSize: String) {
        func pair(_ s: String) -> CGPoint? {
            let parts = s.split(separator: " ").compactMap { Double($0) }
            return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
        }
        guard let origin = pair(defaultOrigin), let size = pair(defaultSize), size.x > 0, size.y > 0 else { return nil }
        defaultCrop = CGRect(x: origin.x, y: origin.y, width: size.x, height: size.y)
        if let o = pair(cameraOrigin), let s = pair(cameraSize), s.x > 0, s.y > 0 {
            cameraCrop = CGRect(x: o.x, y: o.y, width: s.x, height: s.y)
        }
    }

    /// The crop to record, or nil for none (the camera's choice when it records the whole default area).
    public func crop(_ choice: CropChoice) -> RawCrop? {
        let camera = cameraCrop?.intersection(defaultCrop) ?? defaultCrop
        guard !camera.isEmpty else { return nil }
        switch choice {
        case .camera:
            return camera == defaultCrop ? nil : fractions(of: camera)
        case .fourByFive(let position):
            return fractions(of: Self.fourByFive(in: camera, at: position))
        }
    }

    /// The largest rectangle with sides 5:4, its long side along the area's long side, placed in the room left over
    /// according to `position`. The same rectangle as the viewfinder's frame, which is drawn on the unrotated picture.
    public static func fourByFive(in area: CGRect, at position: CropPosition = .centred) -> CGRect {
        let aspect: CGFloat = area.width >= area.height ? 5.0 / 4.0 : 4.0 / 5.0  // width / height
        var w = area.width, h = w / aspect
        if h > area.height { h = area.height; w = h * aspect }
        return CGRect(x: area.minX + (area.width - w) * position.x, y: area.minY + (area.height - h) * position.y,
                      width: w, height: h)
    }

    private func fractions(of r: CGRect) -> RawCrop {
        let d = defaultCrop
        func clamp(_ v: CGFloat) -> Double { Double(min(max(v, 0), 1)) }
        return RawCrop(top: clamp((r.minY - d.minY) / d.height), left: clamp((r.minX - d.minX) / d.width),
                       bottom: clamp((r.maxY - d.minY) / d.height), right: clamp((r.maxX - d.minX) / d.width))
    }
}
