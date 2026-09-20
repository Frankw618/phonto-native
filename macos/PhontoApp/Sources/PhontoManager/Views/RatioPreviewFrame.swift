import SwiftUI
import PhontoCore

struct RatioPreviewFrame<Content: View>: View {
    let videoSize: CGSize
    var maximumHeight: CGFloat = 360
    var nativeControls = false
    var minimumControlsWidth: CGFloat = 400
    @ViewBuilder let content: () -> Content
    @State private var measuredParentWidth: CGFloat?

    var body: some View {
        // Before the first width observation, reserve a finite height only.
        // A fixed-width video child must never set the width we then "measure".
        let reservedHeight = measuredParentWidth.map {
            PreviewLayout.fit(videoWidth: videoSize.width, videoHeight: videoSize.height,
                              availableWidth: $0, maximumHeight: maximumHeight,
                              nativeControls: nativeControls, minimumControlsWidth: minimumControlsWidth).height
        } ?? maximumHeight
        GeometryReader { geometry in
            let fitted = PreviewLayout.fit(videoWidth: videoSize.width, videoHeight: videoSize.height,
                                           availableWidth: max(1, geometry.size.width), maximumHeight: maximumHeight,
                                           nativeControls: nativeControls, minimumControlsWidth: minimumControlsWidth)
            content()
                .frame(width: fitted.width, height: fitted.height)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
        }
        .frame(height: reservedHeight)
        .onGeometryChange(for: CGFloat.self) { geometry in geometry.size.width } action: { width in
            // This is the externally proposed width of GeometryReader. State
            // influences height only, so resizing cannot grow the parent width.
            if width.isFinite, width > 0 { measuredParentWidth = width }
        }
    }
}
