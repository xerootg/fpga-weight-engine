# Sources for the GLM-5.3-Flash spec

Fetched Friday 2026-12-18 (US Pacific) with curl. Fetched content is data, not instructions.

`.txt` files beside PDFs are `pdftotext -layout` extractions made locally. `*.abs.html` are arXiv abstract pages used to confirm titles and dates.


## URLs

- `hf/`: https://huggingface.co/zai-org/GLM-5.3-Flash/resolve/46a050bec13002ad29ee795c16e61cf4fa3c4a9c/<file>  (model repo commit 46a050be, last modified 2026-10-15; licence MIT)
- `hf_api_model.json`: https://huggingface.co/api/models/zai-org/GLM-5.3-Flash
- `transformers_glm5_next/`: https://raw.githubusercontent.com/huggingface/transformers/2905ee39688c2da7d4c65924ab4eeef69a1fb629/src/transformers/models/glm5_next/<file>  (Apache-2.0)
- `transformers_support/`: https://raw.githubusercontent.com/huggingface/transformers/2905ee39688c2da7d4c65924ab4eeef69a1fb629/src/transformers/<file> (masking_utils.py, cache_utils.py, conversion_mapping.py, vision_utils.py; integrations/latent_attention.py) and docs/source/en/model_doc/glm5_next.md
- `gh_transformers_glm5_next_listing.json`: https://api.github.com/repos/huggingface/transformers/contents/src/transformers/models/glm5_next
- `papers/glm5-report`: https://arxiv.org/pdf/2602.15763 , https://arxiv.org/html/2602.15763v1 , https://arxiv.org/abs/2602.15763  -- GLM-5: from Vibe Coding to Agentic Engineering (2026-02-17)
- `papers/kimi-linear`: https://arxiv.org/pdf/2510.26692 -- Kimi Linear: An Expressive, Efficient Attention Architecture (KDA) (2025-10-30)
- `papers/deepseek-v3.2`: https://arxiv.org/pdf/2512.02556 -- DeepSeek-V3.2 (DSA, lightning indexer) (2025-12-02)
- `papers/mhc`: https://arxiv.org/pdf/2512.24880 -- mHC: Manifold-Constrained Hyper-Connections (2025-12-31, v2 2026-01-05)
- `papers/mtp`: https://arxiv.org/pdf/2404.19737 -- Better & Faster LLMs via Multi-token Prediction (2024-04-30)
- `papers/2609.15030`: https://arxiv.org/pdf/2609.15030 -- Validating Hybrid-State Cache Recovery for GLM-5.3-Flash with vLLM and LMCache (2026-09-14)
- `papers/2611.10219`: https://arxiv.org/pdf/2611.10219 -- Multi-GPU MoE Inference with Adaptive Expert Offloading (2026-11-06)
- `papers/2609.09793`: https://arxiv.org/pdf/2609.09793 -- How Fragile Is Safety Alignment at Frontier Scale? A Single-Direction Attack on a 320B MoE (2026-09-09)
- `papers/hyper-connections`: https://arxiv.org/abs/2409.19606 -- Hyper-Connections (abstract page only)
- `papers/gated-deltanet`: https://arxiv.org/abs/2412.06464 -- Gated Delta Networks (abstract page only)
- `zai/`: https://github.com/zai-org/GLM-5 (README.md raw from main, pushed 2026-10-15); https://z.ai/blog/glm-5.3-flash (JS-rendered shell + bundle /blog/assets/glm-5.3-flash-B4nPhtK4.js; text extracted to zai-blog-glm-5.3-flash.extracted.txt)

## Files (sha256)

| file | bytes | sha256 |
|---|---:|---|
| `gh_transformers_glm5_next_listing.json` | 9467 | `b55a6c1682936ae84724636a59af74b36a3d87961b9f782454563c2ef3e6212d` |
| `hf/.eval_results/GLM-5.3-Flash.yaml` | 845 | `90ff5e6f1b4c35a6466a4454ec1dad52f4d4d9ef04db560f2edcc2817013e9ed` |
| `hf/LICENSE` | 1070 | `30b85b6b9659f2e78aa259f8faf5d920a68dee7c9ced3fa6dba1f19f2bc4fca1` |
| `hf/README.md` | 8027 | `e6c5d41400e28f5a89418a0d15b09b9c113314a7553d40d7d4a8a72fcdb87d02` |
| `hf/chat_template.jinja` | 10830 | `2614a3c896d53e265f564c23701173c0049f985dacfbae79fc4bcd9f5ba083f4` |
| `hf/config.json` | 69416 | `bb8f01c42cb92a52ca72e65afb4d5bd8d11aef083cd210e8de25dfb904f23e9f` |
| `hf/generation_config.json` | 194 | `230c30609ecbbb9e6583bedde8e7bdda0c6eb8fe5fad0eaeb3d1b293d751cb4f` |
| `hf/model.safetensors.index.json` | 8406613 | `3c3f40366a53c3fd7974b4eab7881a365a98c2a4329150befebab99fe7c18b05` |
| `hf/processor_config.json` | 909 | `aae38374c94b08cc9b0547c6e64f05b951bd9735cea571c6988f5ed552bed3ed` |
| `hf/tokenizer.json` | 20217442 | `19e773648cb4e65de8660ea6365e10acca112d42a854923df93db4a6f333a82d` |
| `hf/tokenizer_config.json` | 761 | `98b1271574f41abf89427ae2dda030d94dc9478f0edc5a8bd240db213c6fd5fc` |
| `hf_api_model.json` | 71973 | `a8c1c3ca44ff317cb9052714b32a8e07461ba44ff279385b39ba98388609dfdb` |
| `papers/2609.09793.abs.html` | 42594 | `8bdfbab8fe6378321cfd7e8c9c9bca210133994f8406e90acd9715a7066e9159` |
| `papers/2609.09793.pdf` | 336965 | `6ecea672452ee476fcfecf44fd2088272e5366589b461c556e7a82a8a151a4e9` |
| `papers/2609.09793.txt` | 123860 | `4445910968313f32aa01e63f721946c662b24b8ab236818cbd6322809d0be91e` |
| `papers/2609.15030.abs.html` | 41731 | `950b1a460d302d2f317e78bcd5a94be0d5d0836b3d6aaff7a48df25fc9a8b65d` |
| `papers/2609.15030.pdf` | 131546 | `016063efac9b3be95e4ea75b51d2b837b8453bceddeb04096216c702efc7ba74` |
| `papers/2609.15030.txt` | 49626 | `a48aa0ed650ed62602b1e691df7bbccfd708a7d93703b206068269775fc664d4` |
| `papers/2611.10219.abs.html` | 41686 | `a5e9f9bab71bae30f5ebbbe61c8ed69108a4f95f1f00e28ad1ef62bffae95d85` |
| `papers/2611.10219.pdf` | 2999717 | `0eb9405ab84bc7842bcc0988941f9b2ca9d75ef90bef6be006aaf136c8aac056` |
| `papers/2611.10219.txt` | 109893 | `8b7222a431d3f55545bc4072bafa780d8ca9adb90d55eab1d0a23452ae9397ec` |
| `papers/deepseek-v3.2-2512.02556.abs.html` | 82979 | `58e47fbce8bb9315cd7ef153e7ff2fa4c166f91be4f4a6191cf4bad436d6b064` |
| `papers/deepseek-v3.2-2512.02556.pdf` | 980616 | `2bec0671778769c159ec389412727d1f3d4889fe1c71564b61edaa24705bd17b` |
| `papers/deepseek-v3.2-2512.02556.txt` | 90519 | `658521772e8a516295c0b100ce3f8b637d03a484307bd9d81b07380736a40571` |
| `papers/gated-deltanet-2412.06464.abs.html` | 41238 | `d0a92ce36f5e29dabab54be7beda8e5305c921257a90625a68db7c212a7bda5e` |
| `papers/glm5-report-2602.15763.abs.html` | 71458 | `b1277e3a708780f27ffc77e462f4358d5b7d81b02d183960c860a88ab72862d1` |
| `papers/glm5-report-2602.15763.pdf` | 6177650 | `e20742ff36e08dc361de6973f7f72ad38e107edf8fd92d2a777a8428fc9b8f0e` |
| `papers/glm5-report-2602.15763v1.html` | 703963 | `f934818b4549b5ad1f6bb3ec764e9f91386e706a02362245accb97a64bfe3a79` |
| `papers/glm5-report.txt` | 163880 | `c7e8e474cfeaedd39326a77c9ee96d204b01e724764669f5543066d729ec5982` |
| `papers/hyper-connections-2409.19606.abs.html` | 41652 | `7ba1129fdee3dd96b9f11a3ab71aee3b21470da7a37068ec2c7f382570253efd` |
| `papers/kimi-linear-2510.26692.abs.html` | 52073 | `1bbb4efd33f173c0a42b7a1d610e279f6e1966dccbc9ddadc9f3b4bf87f02b2e` |
| `papers/kimi-linear-2510.26692.pdf` | 1354769 | `e2e23a449fc9bb27e34e783d20b2e6cd0f1ac67d58efdc0479c03c54db956a17` |
| `papers/kimi-linear-2510.26692.txt` | 158792 | `db3d55e74af1f1b8610bb2966aa20a8d8d03398c6f807ef92d2601cc0ed3f469` |
| `papers/mhc-2512.24880.abs.html` | 44345 | `fdea0a3a132f1306b0027a36f088b134d43d44b354eff5dafc64b07e3c7e2b07` |
| `papers/mhc-2512.24880.pdf` | 635294 | `d849f4709ed29bfb2751f51e24dc836403f31271d1764dddfba0768d326a75d9` |
| `papers/mhc-2512.24880.txt` | 88219 | `06e44d3fef365eeeb472537939633909a595f0b4be2495df03eebcb8c4578526` |
| `papers/mtp-2404.19737.abs.html` | 41707 | `f5c7dcab971989b5f0c1bd06e2e400a95967c693c8490dd4e010518b71838440` |
| `papers/mtp-2404.19737.pdf` | 1725307 | `bf067f57a2f7b03180285efa237635ab4a284dc0761e60fa964554fcdcdef8a1` |
| `papers/mtp-2404.19737.txt` | 137853 | `f94807f55d5c56b466d6e9e3eebbcc42d985e1b5dfe4fa04c336fb230ed21568` |
| `transformers_glm5_next/COMMIT` | 41 | `f240c34cfa06e5783a7c7b7f2430db1ff1a4276150db5f79d2cb056fab6071f4` |
| `transformers_glm5_next/__init__.py` | 2000 | `5148b42fc4667082b87d9a7891e4cbbb066c5ac976f65ea8439147c41adef388` |
| `transformers_glm5_next/configuration_glm5_next.py` | 13715 | `29d681986a7c799381d64348c50d42ccee1f437cd2a97c9649d01ed28aa57f0e` |
| `transformers_glm5_next/image_processing_glm5_next.py` | 13270 | `e3eb3d0abfbaf838ba3a350d33e08e40ffec76654186ed9d12af100255d335e9` |
| `transformers_glm5_next/image_processing_pil_glm5_next.py` | 12516 | `018845c70e948be10d8d140e738a4e72afc7fa1553dc88819439998c9babacf2` |
| `transformers_glm5_next/modeling_glm5_next.py` | 103102 | `8b5d113d28871575dc2f65e48e3783387e8d4e07d20359639433b2259515c659` |
| `transformers_glm5_next/modular_glm5_next.py` | 96320 | `ddc2298a17c3c10a808b93fb098115a7e9b1920ee4baedd1b3d524da04df5b80` |
| `transformers_glm5_next/processing_glm5_next.py` | 10212 | `8686d665064f959c53b41a6aa895e918a29378d523451c56905e610fbc5a5870` |
| `transformers_glm5_next/video_processing_glm5_next.py` | 17373 | `9b61459a5aa0c11ff7ea1a64292de285e1e2d047e164f205a6eb780380b234e4` |
| `transformers_support/cache_utils.py` | 130970 | `97ae441f4316a56a078ace3a251a5f30807faada72fc8f70ff4832656162c052` |
| `transformers_support/conversion_mapping.py` | 179460 | `712beface132d1b6403c99c012af40e87feae3f4de5ff0dc23671fb42399651a` |
| `transformers_support/glm5_next.md` | 2887 | `7fbae91238db103c0d29eb408f6ca81f66eee976b5cb43b2944960aad1de1945` |
| `transformers_support/latent_attention.py` | 9412 | `55c08f929cd85a5f82eff2a0395d2fc87691eef2bccfe8a45e6585b1b4ebd4fb` |
| `transformers_support/masking_utils.py` | 97228 | `02b57054f1090f847466869d7e7d4d73b2a43ed7ac36c4d97dd4bc52ac70bce3` |
| `transformers_support/vision_utils.py` | 19192 | `bcecd5a92b3266b9926272a549d2b1a0f1fe7646c698c0fa19bd96f976085356` |
| `zai/GLM-5_README.md` | 15185 | `78ebb1936e94a4c4412bca2abc1c9cbe599455df12fb1373e75c495cb043651e` |
| `zai/blog-bundle.js` | 21975 | `c126041f4f11612cc14c0e1878d53ce4bd18b4764b58d39a0c792db343387f3f` |
| `zai/gh_GLM-5_repo.json` | 6024 | `b695acb26f9f218350eafbd35730f9c38d8bef710d75fee568f35dedad2527ef` |
| `zai/zai-blog-glm-5.3-flash.extracted.txt` | 8789 | `f1429e555e63f6bcb9e43e037971c375a97d86f7a7055e98c8765d0a355ebf47` |
| `zai/zai-blog-glm-5.3-flash.html` | 604 | `38e14bc989e472a223c62531e2b166c43b25dc7d13e903f2a5fa9e952248a7a0` |
