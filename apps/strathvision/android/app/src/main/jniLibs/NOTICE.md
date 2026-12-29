# Native libraries

No prebuilt native shared libraries are vendored in this directory.

The `onnxruntime` Flutter plugin (1.4.1) bundles `libonnxruntime.so` for Android `arm64-v8a` and `armeabi-v7a`. An `x86_64` binary (`libonnxruntime.so`, ~16 MB) is intentionally omitted from version control.

If you need to run ONNX Runtime pose/person models on an `x86_64` Android emulator or Chromebook locally, extract `jni/x86_64/libonnxruntime.so` from the official ONNX Runtime 1.15.1 Android AAR into `apps/strathvision/android/app/src/main/jniLibs/x86_64/libonnxruntime.so` (untracked):

- Source: https://repo1.maven.org/maven2/com/microsoft/onnxruntime/onnxruntime-android/1.15.1/onnxruntime-android-1.15.1.aar (`jni/x86_64/libonnxruntime.so`)
- AAR SHA-256: ff98a189aca2e731688d54f7876da49995484e855497d90cf9ffd3fe276d3c63
- License: MIT (https://github.com/microsoft/onnxruntime/blob/v1.15.1/LICENSE)
- Copyright (c) Microsoft Corporation
