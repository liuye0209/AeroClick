# Third-Party Notices

AeroClick is written in pure native Swift 6 with zero external runtime dependencies.
Certain architectural patterns and defensive hardening techniques were inspired by the following open-source project, whose full license notice is preserved below.

---

## walidboulanouar/freefall

- **Repository**: https://github.com/walidboulanouar/freefall
- **License**: MIT License
- **Referenced / Inspired Modules in AeroClick**:
  - `Sources/AeroClick/Voice/LocalWhisperProvider.swift` — strict literal loopback IP validation (`127.0.0.0/8` and `::1`, rejecting `localhost`/userinfo), ephemeral proxy-bypassing `URLSession` (`connectionProxyDictionary = [:]`), 3xx redirect blocking via `URLSessionTaskDelegate`, and lightweight `/models` health probing.
  - `Sources/AeroClick/Voice/STTProvider.swift` — `.appleNative` on-device speech constraints (`requiresOnDeviceRecognition = true`, `supportsOnDeviceRecognition` pre-check) and thread-safe `Once` continuation guard.
  - `Sources/AeroClick/Voice/AudioRecorder.swift` — `AVAudioEngine` hardware `inputFormat(forBus: 0)` validation guard, multi-channel discrete layout `channelMap = [0]` mapping, and `AVAudioConverter` end-of-stream tail drain.

### MIT License

Copyright (c) walidboulanouar (freefall contributors)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
