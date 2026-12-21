# Envoy per-stream load balancing: video tutorial

`envoy-per-stream-load-balancing.mp4` (2:23, 1280x720, narrated, burned-in captions).

Regenerate (macOS only, no downloads: CoreGraphics + `say` + AVFoundation):

    swiftc -O -swift-version 5 build_video.swift -o build_video
    ./build_video /tmp/envoy-work envoy-per-stream-load-balancing.mp4

Edit the `scenes` array for narration and the `vis()` function for per-scene animation.
Preview stills without rendering the whole video: `./build_video /tmp/envoy-work still 20,41,95`.
