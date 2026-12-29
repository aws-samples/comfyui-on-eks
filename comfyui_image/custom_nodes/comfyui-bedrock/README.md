# Amazon Bedrock Nodes for ComfyUI

Custom nodes that integrate Amazon Bedrock foundation models into ComfyUI workflows. Access text generation, image understanding and video creation without local GPU models — all inference runs on AWS.

## Text & Vision Nodes (Converse API)

These two nodes provide access to multiple LLM providers through a single interface. Select the model from the dropdown — no additional setup required.

### Bedrock Text (Converse)

Sends a text prompt to any supported Bedrock LLM and returns generated text. Use for prompt enhancement, creative writing, content generation, or any text task within a workflow.

**Inputs:** prompt, model_id, max_tokens, temperature, top_p, optional system_prompt
**Output:** text (STRING)

### Bedrock Vision (Converse)

Sends an image + text prompt to a multimodal model. Use for image captioning, scene analysis, visual question answering, or extracting information from images.

**Inputs:** image, prompt, model_id, max_tokens, temperature, optional system_prompt
**Output:** text (STRING)

### Available Models

#### Text Generation (Bedrock Text node)

| Provider | Model ID | Notes |
|----------|----------|-------|
| Anthropic (**default**) | `us.anthropic.claude-haiku-5-5` | Latest Claude, fast — node default |
| Anthropic | `us.anthropic.claude-sonnet-5-5` | Latest Claude, balanced |
| Anthropic | `us.anthropic.claude-opus-5-5` | Latest Claude, most capable |
| OpenAI | `us.openai.gpt-6.1-sol` | Latest GPT |
| OpenAI | `us.openai.gpt-6-sol` | GPT 6 |
| OpenAI | `us.openai.gpt-5.5` | GPT 5.5 |
| OpenAI | `openai.gpt-oss-120b-1:0` | 120B (open weight) |
| xAI | `us.xai.grok-4.7` | Latest Grok |
| Mistral | `mistral.mistral-large-3-675b-instruct` | 675B large (open weight) |
| Mistral | `mistral.ministral-3-14b-instruct` | 14B (open weight) |
| Mistral | `mistral.magistral-small-2509` | reasoning (open weight) |
| NVIDIA | `nvidia.nemotron-super-3-120b` | 120B (open weight) |
| NVIDIA | `nvidia.nemotron-nano-3-30b` | 30B (open weight) |
| DeepSeek | `deepseek.v3.2` | V3.2 (open weight) |
| MiniMax | `minimax.minimax-m2.5` | M2.5 (open weight) |
| Z.AI | `zai.glm-5` | GLM-5 (open weight) |
| Qwen | `qwen.qwen3-235b-a22b-2507-v1:0` | 235B MoE (open weight) |
| Qwen | `qwen.qwen3-next-80b-a3b` | 80B MoE (open weight) |
| Qwen | `qwen.qwen3-32b-v1:0` | 32B dense (open weight) |

> Default is **Claude Haiku 5.5**. Claude 5.x rejects `temperature`/`topP`, so the node sends those only when changed from defaults — the default path works across every model above. Amazon Nova has been removed — the Nova line is being deprecated by AWS (Nova Premier already EOL; Nova Canvas/Reel removed earlier). Models in the Bedrock Legacy state (EOL March 30, 2027) — Llama 3.3/4, Nemotron Nano 9B v2, DeepSeek R1 — have also been removed.

#### Vision + Text (Bedrock Vision node)

| Provider | Model ID | Notes |
|----------|----------|-------|
| Anthropic | `us.anthropic.claude-haiku-5-5` | Fast vision (default) |
| Anthropic | `us.anthropic.claude-sonnet-5-5` | Balanced vision |
| Anthropic | `us.anthropic.claude-opus-5-5` | Most capable vision |
| xAI | `us.xai.grok-4.7` | Latest Grok, multimodal |
| Mistral | `us.mistral.pixtral-large-2502-v1:0` | Pixtral Large |
| Mistral | `mistral.ministral-3-14b-instruct` | 14B multimodal (open weight) |
| Mistral | `mistral.ministral-3-8b-instruct` | 8B multimodal (open weight) |
| Qwen | `qwen.qwen3-vl-235b-a22b` | 235B vision-language |

> Llama 4 Scout/Maverick and Gemma 3 27B/12B were removed: they are in the Bedrock Legacy state (EOL March 30, 2027).

## Image Generation & Editing

Bedrock has no Active image model left for these nodes, so all Bedrock Stability
nodes have been removed. Stability AI moved every one of its Bedrock models to the
[Legacy state](https://docs.aws.amazon.com/bedrock/latest/userguide/model-lifecycle-legacy.html)
on November 9, 2026, with end of life on May 9, 2027. That covers text-to-image
(SD 3.5 Large, Stable Image Core and Ultra) and every editing model (inpaint,
outpaint, upscale, remove background, control structure and sketch, search and
replace, search and recolor, style transfer, style guide and erase object).
New customers can't use Legacy models. Amazon's own image models (Nova Canvas,
Titan Image Generator) are deprecated too.

Use local models on the GPU node instead. The auto-model-downloader fetches them
from Hugging Face the first time a workflow needs them:

| Task | Local alternative |
|------|-------------------|
| Text-to-image, image-to-image | SD 3.5 Large / Medium, FLUX.1, SDXL, SD 1.5 checkpoints |
| Inpainting | SD 2 Inpainting (`512-inpainting-ema`) or Qwen Image Edit |
| Upscaling | RealESRGAN x4plus (`upscale_models/`) |
| Structure / sketch guided generation | SD 1.5 ControlNet (depth, scribble, openpose) or Z-Image-Turbo Fun ControlNet Union |
| Instruction-based editing (replace, recolor, erase) | Qwen Image Edit or FLUX.2 |

Background removal and style transfer have no local model in this solution; add a
community custom node for them if you need them.

## Video Generation

### Bedrock Luma Ray v2 (Video)

Text-to-video and image-to-video via Luma Ray v2. Produces 5-9 second clips with configurable aspect ratio. Outputs to S3.

**Inputs:** prompt, s3_output_bucket, s3_output_prefix, aspect_ratio, duration_seconds, optional image
**Output:** s3_video_uri (STRING)

## Node Reference

| Node | Category | Description |
|------|----------|-------------|
| Bedrock Text (Converse) | Bedrock | Text generation with 19 LLMs |
| Bedrock Vision (Converse) | Bedrock | Image understanding with 8 multimodal models |
| Bedrock Luma Ray v2 (Video) | Bedrock/Luma | Text/image-to-video |

## Requirements

- AWS credentials with Bedrock access (provided automatically via EKS pod IAM role)
- Model access must be enabled in the AWS Bedrock console for your account/region
- Region: defaults to `us-west-2` (configurable via `AWS_DEFAULT_REGION`)
