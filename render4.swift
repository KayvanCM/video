// ChatKit launch film #3, long cut (~60s). Copy of render2.swift where every
// caption holds for its whole shot and each shot is trimmed to one complete
// action, so the words and the footage line up. render2/render3 are untouched.
// Draws every frame with Core Graphics (real SF Pro, sub-pixel motion) and
// streams raw BGRA to stdout for ffmpeg. See render.sh.
import AppKit
import CoreGraphics
import ImageIO

let W = 1920, H = 1080, FPS = 30
let DUR = 60.5
let N = Int(DUR * Double(FPS))
let capDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "captures"

// MARK: - Easing

func clamp01(_ x: Double) -> Double { max(0, min(1, x)) }
func prog(_ t: Double, _ a: Double, _ b: Double) -> Double { clamp01((t - a) / (b - a)) }
func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 4) }               // entrances
func easeInOut(_ x: Double) -> Double { x < 0.5 ? 8*x*x*x*x : 1 - pow(-2*x + 2, 4) / 2 } // long camera moves, quartic
func mix(_ a: Double, _ b: Double, _ x: Double) -> Double { a + (b - a) * x }

// MARK: - Images

func load(_ name: String) -> CGImage {
  let url = URL(fileURLWithPath: "\(capDir)/\(name).png")
  let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
  return CGImageSourceCreateImageAtIndex(src, 0, nil)!
}

// Paint out the "Hover any node…" onboarding tip (and its wide drop shadow) by
// tiling a clean 96px column of header + dot grid across it. The source column
// sits right of the shadow; offsets are multiples of 48px (16 CSS px grid at 3x)
// so the dots stay aligned.
func patchCanvasTip(_ img: CGImage) -> CGImage {
  let w = img.width, h = img.height
  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
  let top = 30, height = 385
  let col = img.cropping(to: CGRect(x: 2880, y: top, width: 96, height: height))!
  var x = 1440
  while x < 2880 {
    ctx.draw(col, in: CGRect(x: x, y: h - top - height, width: 96, height: height))
    x += 96
  }
  return ctx.makeImage()!
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

// Paint white rectangles over a frame (source pixels, top-left origin).
func patched(_ img: CGImage, _ rects: [CGRect]) -> CGImage {
  let w = img.width, h = img.height
  let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
  c.setFillColor(CGColor(gray: 1, alpha: 1))
  for r in rects { c.fill(CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height)) }
  return c.makeImage()!
}

// MARK: - Video clips

// A clip is a folder of 30fps JPEG frames unpacked by extract-clip.sh
// (AVFoundation's media services are unavailable inside the sandbox).
final class Clip {
  let dir: String
  let count: Int
  init(_ name: String) {
    dir = "clips/\(name)"
    count = (try? FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".jpg") }.count) ?? 0
    precondition(count > 0, "no frames in \(dir); run extract-clip.sh first")
  }
  // Holds the last frame past the end of the clip
  func frame(at t: Double) -> CGImage? {
    let i = min(count, max(1, Int((t * 30).rounded()) + 1))
    let url = URL(fileURLWithPath: String(format: "%@/%05d.jpg", dir, i))
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
  }
}

enum Source {
  case still(CGImage)
  case video(Clip, inPoint: Double)
}

// MARK: - Frame context (top-left origin)

let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
ctx.translateBy(x: 0, y: CGFloat(H))
ctx.scaleBy(x: 1, y: -1)
ctx.interpolationQuality = .high
ctx.setShouldAntialias(true)
NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

func drawImage(_ img: CGImage, in r: CGRect) {
  ctx.saveGState()
  ctx.translateBy(x: r.minX, y: r.maxY)
  ctx.scaleBy(x: 1, y: -1)
  ctx.draw(img, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
  ctx.restoreGState()
}

// Text is rasterized once at 3x and then moved as a single image. Laying it out
// fresh each frame at fractional positions/scales lets Core Text snap each glyph
// to the pixel grid independently, which reads as letters fluttering.
let textScale: CGFloat = 3
var textCache: [String: (CGImage, CGSize)] = [:]

func textImage(_ s: String, size: CGFloat, weight: NSFont.Weight, gray: CGFloat) -> (CGImage, CGSize) {
  let key = "\(s)|\(size)|\(weight.rawValue)|\(gray)"
  if let hit = textCache[key] { return hit }
  let str = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: size, weight: weight),
    .foregroundColor: NSColor(white: gray, alpha: 1),
    .kern: -0.022 * size,
  ])
  let sz = str.size()
  let pad: CGFloat = 4   // room for antialiased edges
  let pw = Int(ceil((sz.width + pad * 2) * textScale)), ph = Int(ceil((sz.height + pad * 2) * textScale))
  let tctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
  tctx.translateBy(x: 0, y: CGFloat(ph)); tctx.scaleBy(x: textScale, y: -textScale)
  let prev = NSGraphicsContext.current
  NSGraphicsContext.current = NSGraphicsContext(cgContext: tctx, flipped: true)
  str.draw(at: CGPoint(x: pad, y: pad))
  NSGraphicsContext.current = prev
  let out = (tctx.makeImage()!, CGSize(width: sz.width + pad * 2, height: sz.height + pad * 2))
  textCache[key] = out
  return out
}

// Centered text; `y` is the top of the line box.
func drawText(_ s: String, size: CGFloat, weight: NSFont.Weight, gray: CGFloat, alpha: Double,
              y: CGFloat, scale: CGFloat = 1) {
  guard alpha > 0.001 else { return }
  let (img, sz) = textImage(s, size: size, weight: weight, gray: gray)
  ctx.saveGState()
  ctx.setAlpha(CGFloat(alpha))
  ctx.translateBy(x: CGFloat(W) / 2, y: y + sz.height / 2)
  ctx.scaleBy(x: scale, y: scale)
  drawImage(img, in: CGRect(x: -sz.width / 2, y: -sz.height / 2, width: sz.width, height: sz.height))
  ctx.restoreGState()
}

func background() {
  ctx.setFillColor(CGColor(gray: 0, alpha: 1))
  ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
  // Faint center lift so the black has depth
  let g = CGGradient(colorsSpace: space, colors: [CGColor(gray: 0.085, alpha: 1), CGColor(gray: 0, alpha: 1)] as CFArray,
                     locations: [0, 1])!
  let c = CGPoint(x: W / 2, y: Int(Double(H) * 0.56))
  ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: 1100, options: [])
}

// MARK: - Scenes

// One camera move in shot-local seconds: glide from wherever the camera is to
// `focus` at `zoom` between a and b (quartic ease in-out). Chain several to push
// into one detail, hold, then travel to the next.
struct Move {
  let a: Double, b: Double
  let focus: CGPoint
  let zoom: Double
}

struct Shot {
  let src: Source
  let start: Double, end: Double
  let caption: String
  let focus: CGPoint   // normalized 0–1 within the (cropped) source
  let zoom: Double
  var crop: CGRect? = nil   // source pixels, top-left origin (e.g. trim the notch band)
  var push: (Double, Double)? = nil   // push-in window in shot-local seconds; default 1.7…end-0.3
  var moves: [Move]? = nil            // overrides focus/zoom/push with a chain of camera moves
  var patches: [CGRect] = []          // source pixels (after crop) painted white, e.g. stale UI text
}

let winW = 1320.0   // on-screen window width at rest; height follows the source aspect
let restCenterY = 606.0

// Frames are 2400px wide (3456 scaled): trim ~6px top strip, ~12px right scrollbar
let v2Crop = CGRect(x: 0, y: 6, width: 2388, height: 1398)
// Voice is extracted at native 3456px for the deep zoom; same trim at that scale
let voiceCrop = CGRect(x: 0, y: 9, width: 3438, height: 2013)
// The recording predates the fix for unscored promoted cases: cover their "null"
let evalsNullPatches = [CGRect(x: 2318, y: 378, width: 58, height: 30), CGRect(x: 2318, y: 528, width: 58, height: 30)]

let shots = [
  // Agent menu, then the hour tooltip on Live activity; ends before the page scrolls away
  Shot(src: .video(Clip("v2-dash"), inPoint: 0), start: 3.4, end: 8.6, caption: "See Every Conversation, Live.",
       focus: .zero, zoom: 1, crop: v2Crop,
       moves: [Move(a: 2.0, b: 3.3, focus: CGPoint(x: 0.56, y: 0.55), zoom: 1.6)]),
  // + menu opens (1.5s in the clip), then the Advanced Search panel (3.0–4.5s)
  Shot(src: .video(Clip("v2-search"), inPoint: 0.8), start: 8.6, end: 13.2, caption: "Find Any Moment.",
       focus: .zero, zoom: 1, crop: v2Crop,
       moves: [Move(a: 0.5, b: 1.5, focus: CGPoint(x: 0.42, y: 0.24), zoom: 1.5)]),
  // Thumbs-down, the drawer slides out, a tag is picked, Submit, "Feedback submitted" toast.
  // Camera stays at rest so the drawer's own motion reads.
  Shot(src: .video(Clip("v2-flag"), inPoint: 0.5), start: 13.2, end: 18.5, caption: "Flag What Went Wrong.",
       focus: .zero, zoom: 1, crop: v2Crop, moves: []),
  // Deep push onto the now-playing bars, then down to the dock waveform; ends before the cursor leaves
  Shot(src: .video(Clip("v2-voice"), inPoint: 1.0), start: 18.5, end: 24.7, caption: "Hear Every Call.",
       focus: .zero, zoom: 1, crop: voiceCrop,
       moves: [Move(a: 1.2, b: 2.7, focus: CGPoint(x: 0.207, y: 0.262), zoom: 3.4),
               Move(a: 4.0, b: 5.3, focus: CGPoint(x: 0.6, y: 0.965), zoom: 3.0)]),
  // Configuration dropdown opens below, then follow the session drawer through Start Chat
  Shot(src: .video(Clip("v2-testchat"), inPoint: 1.6), start: 24.7, end: 30.7, caption: "Test With Real Sessions.",
       focus: .zero, zoom: 1, crop: v2Crop,
       moves: [Move(a: 0.7, b: 1.8, focus: CGPoint(x: 0.57, y: 0.56), zoom: 2.2),
               Move(a: 2.7, b: 4.0, focus: CGPoint(x: 0.76, y: 0.45), zoom: 1.35)]),
  // Create Radar drawer fills in, File Radar at 10.0s in the clip, then pull back for the toast
  Shot(src: .video(Clip("v2-radar"), inPoint: 4.3), start: 30.7, end: 38.2, caption: "Route Every Issue.",
       focus: .zero, zoom: 1, crop: v2Crop,
       moves: [Move(a: 0.9, b: 2.0, focus: CGPoint(x: 0.78, y: 0.45), zoom: 1.35),
               Move(a: 5.5, b: 6.4, focus: CGPoint(x: 0.5, y: 0.5), zoom: 1.0)]),
  // Pick "AI Agent" from the palette, drop it under "Create ticket", then connect the edge
  Shot(src: .video(Clip("v2-canvas"), inPoint: 0.3), start: 38.2, end: 44.2, caption: "Build Agents Visually.",
       focus: .zero, zoom: 1, crop: voiceCrop,
       moves: [Move(a: 0.9, b: 1.9, focus: CGPoint(x: 0.66, y: 0.46), zoom: 1.45),
               Move(a: 2.4, b: 3.4, focus: CGPoint(x: 0.48, y: 0.66), zoom: 2.2)]),
  // Panel opens, Run re-scores (rows reveal pass/fail), then the result toast
  Shot(src: .video(Clip("v2-evals"), inPoint: 1.5), start: 44.2, end: 50.7, caption: "Test Before You Ship.",
       focus: .zero, zoom: 1, crop: v2Crop,
       moves: [Move(a: 1.2, b: 2.3, focus: CGPoint(x: 0.85, y: 0.3), zoom: 2.0),
               Move(a: 4.2, b: 5.1, focus: CGPoint(x: 0.6, y: 0.1), zoom: 1.5)],
       patches: evalsNullPatches),
  // Register drawer opens, Register is clicked, then back out to the list
  Shot(src: .video(Clip("v2-auto"), inPoint: 1.3), start: 50.7, end: 56.9, caption: "Run It In the Background.",
       focus: .zero, zoom: 1, crop: v2Crop,
       moves: [Move(a: 1.9, b: 2.8, focus: CGPoint(x: 0.8, y: 0.45), zoom: 1.35),
               Move(a: 4.6, b: 5.4, focus: CGPoint(x: 0.5, y: 0.5), zoom: 1.0)]),
]

func drawShot(_ s: Shot, _ t: Double) {
  let u = t - s.start, d = s.end - s.start
  guard u >= 0, u <= d else { return }

  var img: CGImage
  switch s.src {
  case .still(let i): img = i
  case .video(let clip, let inPoint): guard let f = clip.frame(at: inPoint + u) else { return }; img = f
  }
  if let c = s.crop, let cropped = img.cropping(to: c) { img = cropped }
  if !s.patches.isEmpty { img = patched(img, s.patches) }
  let winH = winW * Double(img.height) / Double(img.width)

  let enter = easeOut(prog(u, 0, 1.1))
  let exit = prog(u, d - 0.45, d)
  let alpha = enter * (1 - exit)
  // Keep the window's edges off-screen once it's zoomed past the frame: the
  // visible half-extent at zoom z is 960/(z*winW) wide, 540/(z*winH) tall
  // (normalized), so the focus must stay that far inside the window.
  // Zoomed shots frame the area below the caption (y 200–1080, centered at 640),
  // so the window's top edge stops under the caption instead of behind it.
  func clampFocus(_ f: CGPoint, _ z: Double) -> CGPoint {
    let hw = 960 / (z * winW), hh = 440 / (z * winH)
    let x = hw >= 0.5 ? 0.5 : min(max(Double(f.x), hw), 1 - hw)
    let y = hh >= 0.5 ? 0.5 : min(max(Double(f.y), hh), 1 - hh)
    return CGPoint(x: x, y: y)
  }

  // Camera state: focus (normalized), zoom, and how far off the rest pose we are
  var cf = CGPoint(x: 0.5, y: 0.5), cz = 1.0, pushed = 0.0
  if let moves = s.moves {
    for m in moves {
      let e = easeInOut(prog(u, m.a, m.b))
      let target = clampFocus(m.focus, m.zoom)
      cf = CGPoint(x: mix(Double(cf.x), Double(target.x), e), y: mix(Double(cf.y), Double(target.y), e))
      cz = mix(cz, m.zoom, e)
      pushed = mix(pushed, 1, e)
    }
  } else {
    let push = easeInOut(prog(u, s.push?.0 ?? 1.7, s.push?.1 ?? d - 0.3))
    let target = clampFocus(s.focus, s.zoom)
    cf = CGPoint(x: mix(0.5, Double(target.x), push), y: mix(0.5, Double(target.y), push))
    cz = mix(1, s.zoom, push)
    pushed = push
  }

  // Camera: screen = O + k * (p - F), p in window-local coords centered at origin
  let k = mix(0.94, 1, enter) * cz
  let F = CGPoint(x: (Double(cf.x) - 0.5) * winW, y: (Double(cf.y) - 0.5) * winH)
  let O = CGPoint(x: 960, y: mix(restCenterY + 70 * (1 - enter), 640, pushed))

  let rect = CGRect(x: O.x + CGFloat(k) * (-winW / 2 - F.x), y: O.y + CGFloat(k) * (-winH / 2 - F.y),
                    width: CGFloat(k * winW), height: CGFloat(k * winH))
  let radius = CGFloat(12 * k)

  ctx.saveGState()
  ctx.setAlpha(CGFloat(alpha))
  ctx.beginTransparencyLayer(auxiliaryInfo: nil)
  let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
  ctx.saveGState()
  ctx.addPath(path); ctx.clip()
  drawImage(img, in: rect)
  ctx.restoreGState()
  ctx.addPath(path)
  ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.14))
  ctx.setLineWidth(1)
  ctx.strokePath()
  ctx.endTransparencyLayer()
  ctx.restoreGState()

  // Caption holds for the whole shot so it stays with the action it names.
  // When the camera pushes in and the window reaches the top of the frame,
  // a soft black band fades in behind the caption to keep it legible.
  let band = pushed * (1 - exit)
  if band > 0.001 {
    let g = CGGradient(colorsSpace: space,
                       colors: [CGColor(gray: 0, alpha: 0.96 * band), CGColor(gray: 0, alpha: 0.9 * band), CGColor(gray: 0, alpha: 0)] as CFArray,
                       locations: [0, 0.62, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 280), options: [])
  }
  let capIn = easeOut(prog(u, 0.15, 0.95))
  drawText(s.caption, size: 58, weight: .semibold, gray: 1, alpha: capIn * (1 - exit),
           y: 84 + 14 * (1 - capIn))
}

let wordmark = "\u{F8FF}\u{2009}ChatKit"

func drawTitle(_ t: Double, start: Double, end: Double, sub: String) {
  let u = t - start, d = end - start
  guard u >= 0, u <= d else { return }
  let out = prog(u, d - 0.6, d)
  let a = easeOut(prog(u, 0.2, 1.3)) * (1 - out)
  drawText(wordmark, size: 128, weight: .semibold, gray: 1, alpha: a,
           y: 400, scale: CGFloat(mix(0.965, 1, easeOut(prog(u, 0.2, 1.8)))))
  let b = easeOut(prog(u, 1.2, 2.1)) * (1 - out)
  drawText(sub, size: 40, weight: .medium, gray: 0.63, alpha: b, y: 580 + 10 * (1 - b))
}

// MARK: - Render loop

let out = FileHandle.standardOutput
for f in 0..<N {
  let t = Double(f) / Double(FPS)
  background()
  drawTitle(t, start: 0, end: 3.4, sub: "The Home For Your AI Agents.")
  for s in shots { drawShot(s, t) }
  drawTitle(t, start: 56.9, end: 60.5, sub: "Build. Test. Ship.")
  out.write(Data(bytesNoCopy: ctx.data!, count: W * H * 4, deallocator: .none))
  if f % 90 == 0 { FileHandle.standardError.write("frame \(f)/\(N)\n".data(using: .utf8)!) }
}
