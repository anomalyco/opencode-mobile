import SwiftUI
import UIKit

struct Viewer: View {
  let client: SurfaceClient
  @State private var mode = "Pointer"
  @State private var typing = false
  @State private var name = ""

  var body: some View {
    NavigationStack {
      VStack(spacing: 16) {
        if let image = client.image {
          Stage(image: image, client: client, mode: mode)
            .background(.black, in: RoundedRectangle(cornerRadius: 14))
            .clipShape(RoundedRectangle(cornerRadius: 14))
          if client.controlling {
            HStack {
              Picker("Gesture", selection: $mode) {
                Text("Pointer").tag("Pointer")
                if client.inputs.contains("wheel") { Text("Scroll").tag("Scroll") }
                Text("Pan").tag("Pan")
              }.pickerStyle(.segmented)
              if client.inputs.contains("keyboard") {
                Button("Keyboard", systemImage: "keyboard") { typing.toggle() }
                  .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
              }
              if client.inputs.contains("resize") {
                Button("Resize", systemImage: "arrow.up.left.and.arrow.down.right") {
                  let small = image.size.width > 800
                  client.input([
                    "kind": "resize", "width": small ? 640 : 1280, "height": small ? 900 : 800,
                  ])
                }.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
              }
            }
            if typing {
              Keys(client: client).frame(height: 1)
              Text("Sending keystrokes · Use sample text only").font(.footnote)
            }
          }
          Text("\(client.fps) fps · input ack \(client.latency) ms").font(
            .caption.monospacedDigit())
          Text(client.status + " · " + client.isolation.capitalized).font(.subheadline)
            .foregroundStyle(.secondary)
          if !client.inputs.isEmpty {
            Button {
              if client.controlling {
                typing = false
                client.release()
              } else {
                mode = "Pointer"
                client.take()
              }
            } label: {
              Text(client.controlling ? "Hand Back" : "Take Control").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large)
          }
        } else {
          List {
            Section {
              ForEach(client.offers) { offer in
                Button {
                  name = offer.label
                  client.watch(offer.id)
                } label: {
                  HStack {
                    Label(offer.label, systemImage: "rectangle.on.rectangle")
                    Spacer()
                    Text("Watch").foregroundStyle(.secondary)
                  }.frame(minHeight: 44)
                }
              }
            } footer: {
              Text(client.status)
            }
          }.listStyle(.plain)
        }
      }
      .padding(.horizontal)
      .navigationTitle(client.connected ? name : "Live Surface")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if client.connected {
          Button("Close") {
            client.disconnect()
            client.refresh()
          }
        } else {
          Button("Refresh", systemImage: "arrow.clockwise") { client.refresh() }
        }
      }
      .onChange(of: client.connected) { _, connected in if !connected { typing = false } }
    }
  }
}

private struct Keys: UIViewRepresentable {
  let client: SurfaceClient
  final class Receiver: UIView, UIKeyInput {
    var key: ((String) -> Void)?
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    func insertText(_ text: String) {
      guard text.count == 1 else { return }
      key?(text == "\n" ? "Enter" : text)
    }
    func deleteBackward() { key?("Backspace") }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil { becomeFirstResponder() }
    }
  }
  func makeUIView(context: Context) -> Receiver {
    let receiver = Receiver()
    receiver.key = { client.input(["kind": "keyboard", "key": $0]) }
    return receiver
  }
  func updateUIView(_ view: Receiver, context: Context) {}
}

private struct Stage: UIViewRepresentable {
  let image: UIImage
  let client: SurfaceClient
  let mode: String

  func makeUIView(context: Context) -> Preview { Preview() }
  func updateUIView(_ view: Preview, context: Context) {
    view.update(image, client, mode)
  }

  final class Preview: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    weak var client: SurfaceClient?
    var mode = ""
    var fitted = CGSize.zero
    var last = CACurrentMediaTime()
    lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(moved))
    lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))

    init() {
      super.init(frame: .zero)
      delegate = self
      maximumZoomScale = 5
      addSubview(picture)
      drag.maximumNumberOfTouches = 1
      addGestureRecognizer(drag)
      addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { nil }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
      contentInset = UIEdgeInsets(
        top: max(0, (bounds.height - picture.frame.height) / 2),
        left: max(0, (bounds.width - picture.frame.width) / 2), bottom: 0, right: 0)
    }

    func update(_ image: UIImage, _ client: SurfaceClient, _ mode: String) {
      self.client = client
      self.mode = mode
      drag.isEnabled = client.controlling && mode != "Pan"
      tap.isEnabled = client.controlling && mode == "Pointer"
      panGestureRecognizer.minimumNumberOfTouches = drag.isEnabled ? 2 : 1
      if picture.image?.size != image.size { fitted = .zero }
      picture.image = image
      setNeedsLayout()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard bounds.size != fitted, bounds.width > 0, bounds.height > 0,
        let size = picture.image?.size
      else { return }
      fitted = bounds.size
      zoomScale = 1
      let scale = min(bounds.width / size.width, bounds.height / size.height)
      picture.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
      contentSize = picture.frame.size
      scrollViewDidZoom(self)
    }

    @objc func tapped(_ sender: UITapGestureRecognizer) {
      send(sender.location(in: picture), action: "click")
    }

    @objc func moved(_ sender: UIPanGestureRecognizer) {
      let p = sender.location(in: picture)
      if sender.state == .changed && CACurrentMediaTime() - last < 0.035 { return }
      last = CACurrentMediaTime()
      if mode == "Scroll" {
        let d = sender.translation(in: picture)
        sender.setTranslation(.zero, in: picture)
        send(p, action: "wheel", delta: d)
      } else {
        send(p, action: sender.state == .began ? "down" : sender.state == .changed ? "move" : "up")
      }
    }

    func send(_ p: CGPoint, action: String, delta: CGPoint = .zero) {
      guard picture.bounds.contains(p) || action == "up" else { return }
      let x = min(1, max(0, p.x / picture.bounds.width))
      let y = min(1, max(0, p.y / picture.bounds.height))
      if action == "wheel" {
        client?.input(["kind": "wheel", "x": x, "y": y, "dx": -delta.x, "dy": -delta.y])
      } else {
        client?.input(["kind": "pointer", "action": action, "x": x, "y": y])
      }
    }
  }
}
