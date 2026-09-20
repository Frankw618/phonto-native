import Testing
@testable import PhontoCore

@Test func normalPreviewFramesPreserveLandscapeAndWideAspectRatiosWithoutExtraSpace() {
    for dimensions in [(1920.0, 1080.0), (2520.0, 1080.0)] {
        let size = PreviewLayout.fit(videoWidth: dimensions.0, videoHeight: dimensions.1, availableWidth: 620, maximumHeight: 360)
        #expect(size.width <= 620 && size.height <= 360)
        #expect(abs(size.width / size.height - dimensions.0 / dimensions.1) < 0.000001)
    }
}

@Test func portraitNativeControlsGetMinimumWidthClampedToTheParent() {
    for available in [180.0, 320.0, 620.0] {
        let size = PreviewLayout.fit(videoWidth: 1080, videoHeight: 1920, availableWidth: available, maximumHeight: 360)
        #expect(size.width <= available)
        #expect(size.width >= min(400, available))
        #expect(size.height <= 360)
        // .resizeAspect can display the entire portrait image in this wider box.
        #expect(size.height * 9.0 / 16.0 <= size.width + 0.000001)
    }
}

@Test func nativeControlsGetUsableWidthWithoutUnboundedWindowHeight() {
    let size = PreviewLayout.fit(videoWidth: 1080, videoHeight: 1920, availableWidth: 620, maximumHeight: 360, nativeControls: true)
    #expect(size.width == 620)
    #expect(size.height <= 360)
    let fallback = PreviewLayout.fit(videoWidth: .nan, videoHeight: 0, availableWidth: 620, maximumHeight: 360)
    #expect(fallback.width.isFinite && fallback.height.isFinite && fallback.height > 0)
}

@Test func trimmingKeepsLandscapeFitWhenFilmstripAlreadyFits() {
    // The reported editor offers roughly 649pt: the 16:9 video fits at 640×360,
    // and widening only the trim container to 649pt used to create side bars.
    for available in [620.0, 649.0, 800.0, 1280.0] {
        let normal = PreviewLayout.fit(videoWidth: 3840, videoHeight: 2160,
                                       availableWidth: available, maximumHeight: 360)
        let trimmed = PreviewLayout.fit(videoWidth: 3840, videoHeight: 2160,
                                        availableWidth: available, maximumHeight: 360, nativeControls: true)
        #expect(trimmed == normal)
        #expect(abs(trimmed.width / trimmed.height - 16.0 / 9.0) < 0.000001)
    }
    let wide = PreviewLayout.fit(videoWidth: 2520, videoHeight: 1080,
                                 availableWidth: 649, maximumHeight: 360, nativeControls: true)
    #expect(abs(wide.width / wide.height - 2520.0 / 1080.0) < 0.000001)
}
