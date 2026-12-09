# FaceLiVTv2-S FP32 Core ML

cam-face recognizes faces with this face-embedding model. It is not part of this repository: `fetch.sh`
downloads it, and the app downloads it on first launch, from the `model-1` release asset
`facelivtv2-s-fp32.mlmodelc.zip`. Both install it only if every file matches the hashes below.

- **Input and output.** `input` is a [1, 3, 112, 112] planar RGB tensor in [-1, 1]. `embedding` is a
  [1, 512] vector.
- **Checkpoint.** `facelivtv2-s.pt` from
  https://huggingface.co/novendrastywn/FaceLiVT/resolve/cec8aee5341fb4fede121a960a418b9e6163cc5c/facelivtv2-s.pt
  (18,967,907 bytes, SHA-256 `ec659a5f84476e39a34b2f034f9022a094936d0e8b5429199e2a0db6d686ad6f`). The
  upstream code revision was `d99d86607c7c05540c74e815e5a88847f7e667db`.
- **Conversion.** The checkpoint was exported with its affine layers folded and converted to Core ML
  (FP32). The output agreed with the PyTorch reference, and p50 latency was 1.8 ms on CPU + Neural Engine.
- **No FP16.** The FP16 export (9.6 MB instead of 18.8 MB) failed 8/8 reference fixtures: its minimum
  cosine was 0.975–0.990, below the required 0.9999.
- **`fixtures/`.** It holds `input-N.f32` and `reference-N.f32` pairs: synthetic inputs (no real faces) and
  their PyTorch reference embeddings. The cam-face self-test checks that pair 0 still reproduces its
  reference (cosine > 0.999).

## Measured on LFW

On 2026-12-09, `CamFace --bench-lfw <model.mlmodelc> <lfw dir> <pairs.txt>` (`source/Bench.swift`) ran the app's own
pipeline on [Labeled Faces in the Wild](https://vis-www.cs.umass.edu/lfw/): Vision landmarks, the same alignment and
checks as a scan (`FaceCamera.prepare`), and this model. It used the unaligned `lfw.tgz` (SHA-256
`055f7d9c632d7370e6fb4afc7468d40f970c34a80d4c6f50ffec63f5a8d536c0`) and `pairs.txt` (`ea42330c…dc1592`), on a
MacBook Air. Each test compares one photo against one photo. The app is stricter: it compares 3 frames from your own
camera against 11 enrolled samples.

- **Images.** 9,410 of 9,415 were usable (3 had no face, 1 was out of frame, 1 was too small). Per image, Vision took
  4.7 ms and the model 1.9 ms (p50).
- **Standard 6,000 pairs.** Accuracy was 99.73 % (10-fold). The highest score between two different people was 0.187.

  | Threshold | Strangers accepted (of 3,000) | Same person missed (of 3,000) |
  |---|---|---|
  | 0.30 | 0 | 44 (1.5 %) |
  | 0.40 | 0 | 128 (4.3 %) |
  | **0.45** (the app) | **0** | 237 (7.9 %) |
  | 0.50 | 0 | 441 (14.7 %) |

  LFW pairs mix years, poses and lighting, so the miss rate is far higher than on one person in front of one camera.
- **16.5 million pairs of different names** (the first photo of each of 5,747 people). 32 pairs reached 0.45. By
  name, by pixel comparison and by eye, they were:
  - the same photo filed under two names (4);
  - the same person under two names or spellings, such as Doc and Glenn Rivers, or Bison Dele and Brian Williams;
  - twins or sisters: Tia and Tamara Mowry 0.79, Claire and Morgan Hentzen 0.72, James and Oliver Phelps 0.51,
    Ashley and Mary-Kate Olsen 0.49, Carolina and Isabela Moraes 0.47;
  - one unclear pair, Jaqueline Godoy and Kelly Santos, at 0.54 (one of the two photos is blurred).

  No pair of clearly unrelated strangers reached 0.45. Below it, the highest scores again included sisters (0.40), so
  a twin or a close relative can pass.

These are public photos, not a false-accept rate for your camera and room. The images are not in this repository.

## License and attribution

- The model is **FaceLiVT** by its upstream authors (Hugging Face `novendrastywn/FaceLiVT`), declared
  under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The upstream code is BSD.
- This Core ML file is a format conversion of that checkpoint (an adaptation). It is shared under the same
  license, CC BY-SA 4.0, with no other changes and no warranty.
- **Training data provenance is unresolved.** Face-recognition training sets often carry their own terms
  (many are research or non-commercial only), and the upstream release does not say which ones were used.
  The model is distributed separately from the app (the `model-1` release) so it can be withdrawn without
  touching the app. Do not use it commercially unless you have cleared that yourself.
- The cam-face code (MIT) does not cover this model.

`build.sh`, `fetch.sh` and `source/ModelStore.swift` check these hashes:

```
34ce571f55acb52339e643590de95febf6a1c2dacaad5d3d914ffff5ae74a28a  model.mil
fd6f920585c97d9465e4926f08e54fc764a0616e3350b61ab87ec4c418a34c9e  coremldata.bin
1af697c914162e68e907b6bbf40e80ed5c15cfafe7d92decf63acc6fc17060eb  weights/weight.bin
c49efc5f6608106aadd8ec7bc8c73904091cfbeef6e2cee197bdc0396ddb3223  analytics/coremldata.bin
```
