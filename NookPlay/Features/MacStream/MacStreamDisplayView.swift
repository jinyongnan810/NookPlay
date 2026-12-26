//
//  MacStreamDisplayView.swift
//  NookPlay
//

import AVFoundation
import SwiftUI
import UIKit

/// UIKit host view whose backing layer is an `AVSampleBufferDisplayLayer` for zero-copy streaming.
final class SampleBufferHostUIView: UIView {
    /// Forces UIKit to back this view directly with `AVSampleBufferDisplayLayer`.
    override static var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    /// Strongly typed accessor for the underlying sample buffer display layer.
    var displayLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable:next force_cast
        layer as! AVSampleBufferDisplayLayer
    }

    /// Configures aspect-fit video gravity and disables implicit Core Animation transitions.
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    /// Required storyboard initializer.
    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// SwiftUI wrapper attaching the live Mac stream's `AVSampleBufferDisplayLayer` to a session.
struct MacStreamDisplayView: UIViewRepresentable {
    /// Active streaming session supplying encoded video sample buffers.
    let session: MacStreamSession

    /// Creates the display-layer host view and attaches it to `session`.
    func makeUIView(context _: Context) -> SampleBufferHostUIView {
        let view = SampleBufferHostUIView()
        session.attachDisplayLayer(view.displayLayer)
        return view
    }

    /// Keeps the attached display layer synchronized across SwiftUI updates.
    func updateUIView(_ uiView: SampleBufferHostUIView, context _: Context) {
        session.attachDisplayLayer(uiView.displayLayer)
    }

    /// Detaches the display layer when the SwiftUI view leaves the hierarchy.
    static func dismantleUIView(_ uiView: SampleBufferHostUIView, coordinator _: ()) {
        uiView.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }
}
