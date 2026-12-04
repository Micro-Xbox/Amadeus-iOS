# Algorithm attribution

`Sources/E5Check/E5Tokenizer.swift` contains a Swift adaptation of the Darts character-map traversal and grapheme/scalar normalization algorithm from Hugging Face **spm_precompiled**, revision `c00612e48dda9b8b31a5d2d09530f5caa666d5c0`, under Apache License 2.0:

- https://github.com/huggingface/spm_precompiled/blob/c00612e48dda9b8b31a5d2d09530f5caa666d5c0/src/lib.rs
- Full license: [ThirdParty/Apache-2.0.txt](ThirdParty/Apache-2.0.txt).

The adaptation reads the checkpoint's binary map in Swift and adds bounds validation; it does not embed the upstream Rust runtime. The single-best Unigram dynamic program is independently written for this checkpoint; reference behavior and special-token handling were checked against Hugging Face tokenizers and swift-transformers. The latter candidate is not a dependency of the final Swift package.

Model/tokenizer assets retain their upstream provenance in `../embedding-model.json` and the generated fixture manifest; they are not included in this package's source tree.
