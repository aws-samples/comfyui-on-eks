## What's this

A solution to deploy [ComfyUI](https://github.com/comfyanonymous/ComfyUI) on Amazon EKS with GPU acceleration, auto-scaling, and secure external access via CloudFront.

## Solution Features

1. **Infrastructure as Code (IaC) Deployment**: Using [AWS CDK](https://aws.amazon.com/cdk/) and [Amazon EKS Blueprints](https://aws-quickstart.github.io/cdk-eks-blueprints/) to manage the [Amazon EKS](https://aws.amazon.com/eks/) cluster that hosts ComfyUI.
2. **Dynamic Scaling with Karpenter**: [Karpenter](https://karpenter.sh/) v1.3 provisions GPU nodes on demand, scaling to zero when idle.
3. **Cost Savings with Amazon Spot Instances**: [Amazon Spot instances](https://aws.amazon.com/ec2/spot/) reduce GPU instance costs (g6.2xlarge / g5.2xlarge).
4. **Optimized Use of GPU Instance Store**: Models are synced to local [instance store](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/InstanceStorage.html) NVMe for fast loading and switching.
5. **Direct Image Writing with S3 CSI Driver**: Generated images are written directly to [Amazon S3](https://aws.amazon.com/s3/) using [Mountpoint for S3 CSI driver](https://docs.aws.amazon.com/eks/latest/userguide/s3-csi.html) v2.5.
6. **Secure Access via CloudFront VPC Origins**: [Amazon CloudFront](https://aws.amazon.com/cloudfront/) connects to the internal ALB via [VPC Origins](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) — the ALB is never exposed to the internet.
7. **Serverless Event-Triggered Model Synchronization**: S3 events trigger a Lambda function to sync model files across all GPU nodes via SSM.
8. **CodeBuild for Builds and Model Downloads**: Container images and model downloads run on [AWS CodeBuild](https://aws.amazon.com/codebuild/) — no local Docker, GPU, disk space, or bandwidth required. Models download at 200+ MiB/s directly from HuggingFace to S3.
9. **Amazon Bedrock Integration**: Built-in custom nodes for [Amazon Bedrock](https://aws.amazon.com/bedrock/) — text-to-video (Luma Ray v2), prompt enhancement (Claude, GPT, Mistral, Qwen3 and others), and image understanding (vision models).

## Security Considerations

1. **Network Access Control**:
   - The ALB is configured as **internal only** and is not reachable from the internet
   - CloudFront accesses the ALB through VPC Origins (AWS PrivateLink — traffic never traverses the public internet)
   - All resources are deployed in private subnets with NAT gateway egress
   - Kubernetes NetworkPolicy restricts pod ingress to ALB subnets only (port 8848) and limits egress to DNS + HTTPS

2. **IAM and Least Privilege**:
   - All IAM roles use scoped inline policies with specific resource ARN patterns (no wildcards except where AWS APIs require them)
   - Bedrock access is scoped to InvokeModel on foundation models and account-owned inference profiles; the foundation-model ARN is region-wildcarded because cross-region inference profiles (`us.*` models) route to foundation models in several regions
   - S3 model sync uses checksum verification (`--checksum-mode ENABLED`)
   - Node IMDSv2 enforced with hop limit of 1 (containers cannot reach node metadata)

3. **Supply Chain Security**:
   - All npm dependencies pinned to exact versions with vulnerability overrides
   - Dockerfile pins ComfyUI and Florence2 to immutable commit SHAs
   - External tool downloads (eksctl, kubectl) use SHA256 checksum verification
   - Container images scanned on push via ECR image scanning
   - Weekly automated image rebuilds pick up OS security patches

4. **Access Security Recommendations** (not included by default — add for production):
   - Implement authentication in front of CloudFront (e.g., AWS WAF, Cognito, Lambda@Edge)
   - Restrict CloudFront access with signed URLs or cookies
   - For end-to-end TLS (CloudFront → ALB), add ACM Private CA and HTTPS listener on the ALB

5. **Resource Tagging**:
   - All AWS resources are tagged with `Project: comfyui-on-eks` via CDK global tags
   - Kubernetes resources use the label `project: comfyui-on-eks`

## Solution Architecture

![Architecture](images/arch.png)

The solution's architecture is structured into two distinct phases: the deployment phase and the user interaction phase.

**Deployment Phase**

1. **Model Storage in S3**: ComfyUI's models are stored in **S3 for models**, following the same directory structure as the native `ComfyUI/models` directory.
2. **GPU Node Initialization in EKS Cluster**: When GPU nodes in the EKS cluster are initiated, they format the local Instance store and synchronize the models from S3 to the local Instance store using user-data scripts.
3. **Running ComfyUI Pods in EKS**: Pods operating ComfyUI effectively link the Instance store directory on the node to the pod's internal models directory, facilitating seamless model access and loading.
4. **Model Sync with Lambda Trigger**: When models are uploaded to or deleted from S3, a Lambda function is triggered to synchronize the models from S3 to the local Instance store on all GPU nodes via SSM commands.
5. **Output Mapping to S3**: Pods running ComfyUI map the `ComfyUI/output` directory to **S3 for outputs** with PVC (Persistent Volume Claim) methods.



**User Interaction Phase**

1. **Request Routing**: When a user request reaches the EKS pod through CloudFront --> ALB, the pod first loads the model from the Instance store.
2. **Image Storage Post-Inference**: After inference, the pod stores the image in the `ComfyUI/output` directory, which is directly written to S3 using the S3 CSI driver.
3. **Performance Advantages of Instance Store**: Thanks to the performance benefits of the Instance store, the time taken for initial model loading and model switching is significantly reduced.

## Image Generation Demo

Once deployed, you can access and use the ComfyUI frontend directly through a browser by visiting the domain name of CloudFront or the domain name of Kubernetes Ingress.

![ComfyUI-Web](images/comfyui-web.png)

You can also interact with ComfyUI by saving its workflow as a JSON file that's callable via an API. This method facilitates better integration with your own platforms and systems. For reference on how to make these calls, see the code in `comfyui-on-eks/test/invoke_comfyui_api.py`.

![ComfyUI-API](images/comfyui-api.png)

## Amazon Bedrock Integration

This solution includes custom ComfyUI nodes that connect to [Amazon Bedrock](https://aws.amazon.com/bedrock/) foundation models, enabling cloud-powered video generation, image understanding and LLM-based prompt enhancement — all without managing model infrastructure.

The nodes communicate with Bedrock via EKS Pod Identity. The deploy script automatically creates a role with an IAM policy granting `bedrock:InvokeModel`, `bedrock:InvokeModelWithResponseStream`, `bedrock:StartAsyncInvoke`, and `bedrock:GetAsyncInvoke` permissions (scoped to the deployment region). No API keys or manual configuration are needed inside ComfyUI.

### Available Nodes

| Node | Category | Description | Use Case |
|------|----------|-------------|----------|
| **Bedrock Text (Converse)** | Bedrock | Text generation via Converse API | Prompt enhancement, creative writing |
| **Bedrock Vision (Converse)** | Bedrock | Image+text understanding via Converse API | Image captioning, scene analysis |
| **Bedrock Luma Ray v2 (Video)** | Bedrock/Luma | Text/image-to-video generation | Short video clips (5-9s) written to S3 |

### Supported Models

> For a complete list of all Bedrock nodes, models, and parameters, see the [Bedrock Nodes README](comfyui_image/custom_nodes/comfyui-bedrock/README.md).

**Text/Vision (Converse API)** — accessible via the "Bedrock Text (Converse)" and "Bedrock Vision (Converse)" nodes:

| Provider | Model ID | Type |
|----------|----------|------|
| Anthropic (**default**) | `us.anthropic.claude-haiku-5-5`, `us.anthropic.claude-sonnet-5-5`, `us.anthropic.claude-opus-5-5` (latest 5.x line) | Text + Vision |
| OpenAI | `us.openai.gpt-6.1-sol`, `us.openai.gpt-6-sol`, `us.openai.gpt-5.5`, `openai.gpt-oss-120b-1:0` (open weight) | Text |
| xAI | `us.xai.grok-4.7` | Text + Vision |
| Mistral | `mistral.mistral-large-3-675b-instruct`, `mistral.ministral-3-14b-instruct`, `mistral.ministral-3-8b-instruct`, `mistral.magistral-small-2509`, `us.mistral.pixtral-large-2502-v1:0` | Text + Vision |
| NVIDIA | `nvidia.nemotron-super-3-120b`, `nvidia.nemotron-nano-3-30b` | Text |
| DeepSeek | `deepseek.v3.2` | Text |
| MiniMax | `minimax.minimax-m2.5` | Text |
| Z.AI | `zai.glm-5` | Text |
| Qwen | `qwen.qwen3-235b-a22b-2507-v1:0`, `qwen.qwen3-next-80b-a3b`, `qwen.qwen3-32b-v1:0`, `qwen.qwen3-vl-235b-a22b` | Text + Vision |

> The Converse nodes default to **Claude Haiku 5.5**. The Claude 5.x models reject the `temperature`/`topP` sampling knobs, so the nodes send those only when you change them from their defaults — the default path works across every listed model. Amazon Nova has been removed — the Nova line is being deprecated by AWS (Nova Premier already EOL; Nova Canvas/Reel removed earlier). Models in the [Bedrock Legacy state](https://docs.aws.amazon.com/bedrock/latest/userguide/model-lifecycle-legacy.html) with a March 30, 2027 end of life (Llama 3.3 and 4, Gemma 3, Nemotron Nano 9B v2, DeepSeek R1) have also been removed.

**Image generation and editing:** no Bedrock nodes. Stability AI moved every one of its Bedrock models to the [Legacy state](https://docs.aws.amazon.com/bedrock/latest/userguide/model-lifecycle-legacy.html) on November 9, 2026 (end of life May 9, 2027): SD 3.5 Large, Stable Image Core and Ultra, and all the editing models (inpaint, outpaint, upscale, remove background, control, search and replace/recolor, style transfer/guide, erase object). New customers can't use Legacy models, so all Bedrock Stability nodes have been removed. Use local models instead, which the auto-model-downloader fetches from Hugging Face: SD 3.5, FLUX.1, SDXL and SD 1.5 for text-to-image, SD 2 Inpainting or Qwen Image Edit for inpainting and editing, RealESRGAN for upscaling, and ControlNet or the Z-Image-Turbo Fun ControlNet Union for guided generation.

**Video Generation (StartAsyncInvoke API)**

| Model ID | Provider | Capability |
|----------|----------|------------|
| `luma.ray-v2:0` | Luma AI | Text-to-video, image-to-video (5-9s clips, written to S3) |

### How Bedrock Access Works

1. During deployment, `deploy_infra.sh` creates an IAM role with an inline policy (`BedrockInvokeAccess`) scoped to the deployment region:
   ```json
   {
     "Effect": "Allow",
     "Action": ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream", "bedrock:StartAsyncInvoke", "bedrock:GetAsyncInvoke"],
     "Resource": [
       "arn:aws:bedrock:*::foundation-model/*",
       "arn:aws:bedrock:*:<ACCOUNT>:inference-profile/*"
     ]
   }
   ```
2. The role is associated with the ComfyUI service account via EKS Pod Identity
3. ComfyUI pods inherit this permission automatically — no credentials or environment variables needed
4. The custom nodes use `boto3` to call Bedrock APIs directly from within the pod

### Prerequisites

1. Enable the desired model access in the [Bedrock console](https://console.aws.amazon.com/bedrock/home#/modelaccess) (Claude, Mistral, Qwen, Luma — the Converse nodes default to Claude Haiku; Amazon Nova has been removed as it is being deprecated)
2. For Luma Ray v2 video: provide an S3 bucket for video output (the node writes async results to S3)
3. The deploy script handles all IAM configuration automatically

### Example Workflows

**Prompt Enhancement** — Use the Bedrock Text node (defaults to Claude Haiku; any listed model works):
1. Connect a simple text prompt (e.g., "a cat in a garden")
2. Set system prompt to "Enhance this prompt for Stable Diffusion with rich visual details"
3. Connect the output text to the positive prompt of a KSampler node

**Image Generation** — Use a local checkpoint workflow (e.g. `test/test_workflows/sd3_api.json` for SD 3.5 Large or `flux_dev_ckpt.json` for FLUX.1-dev). Queue it and the auto-model-downloader fetches any missing model from S3 or Hugging Face first.

**Upscaling** — Use a local upscale model:
1. Add a **Load Upscale Model** node and pick `RealESRGAN_x4plus.safetensors`
2. Connect it and any IMAGE output to an **Upscale Image (using Model)** node
3. Connect the upscaled IMAGE to a save node

**Video Generation** — Use the Bedrock Luma Ray v2 node:
1. Enter a text prompt describing the video scene
2. Optionally connect an IMAGE as the first frame
3. Provide an S3 bucket/prefix for the output video
4. The node returns the S3 URI of the generated .mp4 file (5-9 seconds)

## Deployment Instructions

### Prerequisites

- AWS account with sufficient vCPU quota for G instances (at least 8 vCPU for g6.2xlarge/g5.2xlarge)
- Ubuntu instance with 50GB+ disk space (for automated deployment), or macOS for local CDK operations
- AWS CLI configured with appropriate permissions

### 1. Clone and prepare

```shell
git clone https://github.com/aws-samples/comfyui-on-eks ~/comfyui-on-eks
cd ~/comfyui-on-eks
```

To deploy in a different region, edit `auto_deploy/env.sh`:
```shell
export AWS_DEFAULT_REGION="us-west-2"  # Change to your target region
```

To use a non-default AWS profile:
```shell
export AWS_PROFILE=your-profile-name
```

### 2. Install dependencies

```shell
cd ~/comfyui-on-eks/auto_deploy/ && bash env_prepare.sh
```

This installs AWS CLI, eksctl, kubectl, Node.js, CDK CLI, and npm packages.

### 3. Deploy

```shell
source ~/.bashrc && cd ~/comfyui-on-eks/auto_deploy/ && bash deploy_infra.sh
```

This deploys all stacks in order:

1. EKS cluster
2. Lambda (model sync)
3. S3 buckets
4. ECR + CodeBuild projects
5. **Tier 1 model download** (blocks until essential models are in S3)
6. **Full model download** (runs in background via CodeBuild)
7. Container image build (CodeBuild)
8. Karpenter node pool
9. S3 PV/PVC
10. S3 CSI driver
11. ComfyUI deployment
12. CloudFront distribution

### 4. Access

After deployment, access ComfyUI via the CloudFront URL output by the `ComfyUI-on-EKS-CloudFront` stack.

If [VPC Block Public Access](https://docs.aws.amazon.com/vpc/latest/userguide/security-vpc-bpa.html) is turned on in the account and Region, CloudFront VPC origins can't attach to the VPC's subnets, so `deploy_infra.sh` skips the CloudFront stack and prints a warning. The script doesn't change that setting. ComfyUI still runs behind the internal ALB; reach it with `kubectl port-forward svc/comfyui-service 8848:8848` and open http://localhost:8848. To use CloudFront, ask your account's security owner whether a Block Public Access exclusion for the VPC's private subnets is allowed, then deploy the `ComfyUI-on-EKS-CloudFront` stack.

### 5. Delete all resources

```shell
cd ~/comfyui-on-eks/auto_deploy/ && bash destroy_infra.sh
```

## Model Management

### How Models Are Loaded

Models are downloaded from HuggingFace and stored in S3 using a dedicated [AWS CodeBuild](https://aws.amazon.com/codebuild/) project (`comfyui-model-download`). This approach has several advantages over downloading locally:

- **Fast**: CodeBuild runs inside AWS with direct network path to both HuggingFace and S3 (200+ MiB/s)
- **No local resources**: No local disk space or bandwidth required
- **Reliable**: Built-in retries, up to 4-hour timeout, and skip-if-exists logic
- **Tiered**: Essential models (Tier 1) download first to unblock deployment; remaining models download in background

### Deployment Flow

```
deploy_infra.sh
    |
    |--> cdk_deploy_ecr()           # Creates CodeBuild projects
    |--> upload_models_to_s3_tier1() # Triggers CodeBuild (tier1) - BLOCKS
    |       Downloads: z_image_turbo, qwen_3_4b, ae.safetensors, RealESRGAN
    |       (~15 GB, takes ~2 minutes)
    |
    |--> upload_models_to_s3_all()   # Triggers CodeBuild (all) - BACKGROUND
    |       Downloads: SD 1.5/XL, Flux, Qwen Image, Wan 2.2, ACE Step, etc.
    |       (~130 GB, takes ~30 minutes)
    |
    |--> deploy_comfyui()            # Pod starts with Tier 1 models ready
```

### Included Models (~38 files, ~130 GB)

| Category | Models | Used By |
|----------|--------|---------|
| **diffusion_models/** | z_image_turbo, qwen_image, qwen_image_edit, wan2.2 (i2v high/low noise), acestep_v1.5_turbo, lotus-depth | Templates 01-05, Flux, Qwen, Wan |
| **text_encoders/** | qwen_3_4b, clip_l, t5xxl_fp16, qwen_2.5_vl_7b, umt5_xxl, qwen_0.6b/4b_ace15 | All workflows |
| **checkpoints/** | SD 1.5, SDXL base/refiner, DreamShaper 8, SD2 inpainting, SD2.1, SVD, hunyuan_3d_v2.1, flux1-dev-fp8 (all-in-one) | Archived, 3D and Flux checkpoint workflows |
| **vae/** | ae, vae-ft-mse, qwen_image_vae, wan_2.1_vae, ace_1.5_vae | All workflows |
| **controlnet/** | scribble, openpose, depth (SD1.5 fp16) | Archived ControlNet workflows |
| **upscale_models/** | RealESRGAN_x4plus | Image upscale workflows |
| **loras/** | Qwen Lightning, Wan 2.2 lightx2v, Qwen Edit Lightning | Speed up Qwen/Wan workflows |
| **model_patches/** | Z-Image-Turbo-Fun-Controlnet-Union | ControlNet for z_image_turbo |

### Adding Custom Models

To add your own models after deployment:

```shell
# The S3 models bucket (comfyui-models-<ACCOUNT>-<REGION>) is created automatically
# by the CDK deployment. Upload follows ComfyUI/models directory structure:
aws s3 cp my-model.safetensors s3://comfyui-models-<ACCOUNT>-<REGION>/checkpoints/

# The Lambda trigger automatically syncs to GPU nodes via SSM
# Or trigger a manual download via CodeBuild:
cd test/ && bash download_models_codebuild.sh <region> <profile> all
```

### Re-running Model Downloads

If you need to re-download models (e.g., after adding new entries to `buildspec_models.yml`):

```shell
cd ~/comfyui-on-eks/test
bash download_models_codebuild.sh us-west-2 default all
```

The CodeBuild job skips models that already exist in S3, so re-runs are safe and only download missing files.

### On-Demand Model Downloads (Auto Model Downloader)

Beyond the pre-loaded models, the solution includes an **auto-download extension** that transparently fetches missing models when a workflow needs them. This means the full catalog of ~90 models is available on demand without pre-loading everything.

**How it works:**

1. User loads any workflow template and clicks "Queue Prompt"
2. The extension intercepts the prompt, scans for model file references
3. If models are missing, it shows a download progress notification in the UI
4. Models are downloaded from S3 (or HuggingFace as fallback) to the local instance store
5. Dependencies (text encoders, VAEs) are automatically co-downloaded
6. Once all models are present, the workflow executes automatically

**User experience:** No new nodes to learn, no manual intervention. Workflows that reference models not yet on disk simply take longer on first run, then work instantly on subsequent runs.

**Supported model catalog** (~90 models across 20+ capability groups):

| Group | Capability | Models |
|-------|-----------|--------|
| `z_image_turbo` | Fast text-to-image | z_image_turbo + qwen_3_4b + ae VAE |
| `flux1_dev` | High-quality text-to-image | flux1-dev-fp8 + clip_l + t5xxl |
| `flux2_dev` | Instruction-based editing | flux2 + mistral_3_small + decoder |
| `qwen_image` | Qwen text-to-image | qwen_image + qwen_2.5_vl + vae |
| `qwen_image_edit` | Qwen instruction editing | qwen_image_edit + encoder + vae |
| `wan22_i2v` | Image-to-video | Wan 2.2 14B i2v (high/low noise) |
| `wan22_t2v` | Text-to-video | Wan 2.2 14B t2v (high/low noise) |
| `wan21_vace` | Video inpainting | Wan 2.1 VACE 14B |
| `ltx23` | LTX video gen + upscale | LTX 2.3 22B + gemma + spatial upscaler |
| `ltx2_controlnet` | Video ControlNet | LTX 2.0 + canny/depth/pose LoRAs |
| `ace_step` | Audio generation | ACE Step 1.5 turbo |
| `capybara` | HunyuanImage | Capybara + qwen_2.5_vl + sigclip |
| `hunyuan_3d` | 3D model generation | Hunyuan 3D v2.1 |
| `sd15` | SD 1.5 workflows | SD 1.5 + DreamShaper + MSE VAE |
| `sdxl` | SDXL workflows | SDXL Base + Refiner |

The catalog is defined in `comfyui_image/custom_nodes/comfyui-auto-model-downloader/model_catalog.json` and can be extended by adding new entries.

> **Gated models.** The original Black Forest Labs FLUX.1-dev and FLUX.1-schnell bf16 files (`flux1-dev.safetensors`, `flux1-schnell.safetensors`, used by `test/test_workflows/flux_dev.json` and `flux_schnell.json`) require a Hugging Face account that has accepted the model licence, so they cannot be auto-downloaded. Use the ungated Comfy-Org fp8 builds instead (`flux_dev_ckpt.json`, `flux_schnell_ckpt.json`), or accept the licence on Hugging Face, download the file yourself and upload it to the models bucket under `diffusion_models/`.

## Component Versions

| Component | Version |
|-----------|---------|
| Amazon EKS | 1.36 |
| Karpenter | 1.15.1 |
| NVIDIA GPU Operator | v26.7.2 (driver/toolkit from AMI) |
| ComfyUI | v0.45.1 |
| PyTorch | 2.14.1 (CUDA 13.2) |
| Mountpoint S3 CSI Driver | v2.9.2 |
| AWS CDK | aws-cdk-lib 2.280.0 (CLI 2.1152.0) |
| EKS Blueprints | 1.19.0 |
| Node AMI | AL2023 GPU (driver 580+) |

## Cost Analysis

> Cost estimates based on AWS on-demand pricing in us-west-2 as of June 2026. See [EC2 pricing](https://aws.amazon.com/ec2/pricing/on-demand/) and [EKS pricing](https://aws.amazon.com/eks/pricing/) for current rates.

Assuming the following scenario:

* Deploying 1 g5.2xlarge instance for image generation
* Generating a 1024x1024 image takes average 9 seconds, with average size of 1.5MB
* Daily usage time is 8 hours, with 20 days of usage per month
* The number of images that can be generated per month is 8 x 20 x 3600 / 9 = 64000
* The total size of images to be stored each month is 64000 x 1.5MB / 1000 = 96GB
* DTO traffic size is approximately 100GB (96GB + HTTP requests)
* ComfyUI images of different versions total 20GB

The total cost of deploying this solution in us-west-2 is approximately **$450/month** (varies by instance pricing):

| Service | Pricing | Detail |
| --- | --- | --- |
| Amazon EKS (Control Plane) | $73 | Fixed Pricing |
| Amazon EC2 (GPU Node) | $193.92 | 1 g5.2xlarge (On-Demand), 8h/day x 20 days |
| Amazon EC2 (System Nodes) | $137.68 | 2 t3a.xlarge (1yr RI No Upfront) |
| Amazon S3 (models) | $2.3 | 100GB x $0.023/GB |
| Amazon S3 (outputs) | $2.21 | ~96GB/month rotated |
| Amazon ECR | $2 | 20GB images x $0.1/GB |
| AWS ALB (internal) | $22.27 | Fixed + LCU charges |
| Amazon CloudFront | $8.5 | 100GB DTO x $0.085/GB |

## CloudFormation Stacks

| Stack | Description |
|-------|-------------|
| `ComfyUI-on-EKS-Cluster` | EKS cluster with GPU nodes and Karpenter autoscaling |
| `ComfyUI-on-EKS-CloudFront` | CloudFront distribution with VPC origin for secure access |
| `ComfyUI-on-EKS-Models` | S3 bucket for models and Lambda for sync to GPU nodes |
| `ComfyUI-on-EKS-S3` | S3 buckets for workflow inputs and image outputs |
| `ComfyUI-on-EKS-ECR` | ECR repository, CodeBuild for container images, and CodeBuild for model downloads |

## Change logs

### 2026.12.29 -- Bedrock Stability nodes removed, security updates

- **Breaking:** all Bedrock Stability editing nodes are removed. Stability AI moved every Bedrock
  model to Legacy (end of life 2027-05-09), and new customers can't use Legacy models. Use the
  local inpaint, upscale and ControlNet models instead.
- aws-cdk-lib 2.280.0 clears the remaining Dependabot alerts (minimatch, semver).
- The deploy skips CloudFront with a clear message when VPC Block Public Access is on.

### 2026.11.10 -- Model lifecycle and platform refresh

- **Breaking:** the Bedrock Stability Generate node and Legacy Converse models (Llama, Gemma,
  DeepSeek R1) are removed. Text-to-image runs on local checkpoints. New Converse models added,
  including Grok 4.7, gpt-oss and DeepSeek V3.2.
- Platform: EKS 1.36, Karpenter 1.15, ComfyUI v0.45.1, CUDA 13.2, PyTorch 2.14.
- ComfyUI starts with `--offline`, which blocks the route that uploads installation details to
  Comfy-Org's cloud.
- First-time deploys into new accounts work: the GPU instance store is mounted correctly, Spot
  launches succeed, and broken Hugging Face model sources are replaced and pinned by sha256.

### 2026.10.19 -- ComfyUI upgrade

- ComfyUI v0.21.1 -> v0.41.3, adding native support for Flux.2, Z-Image, Qwen Image Edit,
  Wan 2.2 and LTX-Video 2.

### 2026.06.19 -- Security hardening

- Fixed all high and medium findings from a security assessment: least-privilege IAM,
  NetworkPolicy restricted to the ALB subnets, pinned dependencies with checksum verification,
  and S3 access logging.

### 2026.05.20 -- Major upgrade

- CloudFront VPC origins keep the ALB internal, container builds moved to CodeBuild, and EKS,
  Karpenter, CUDA and the S3 CSI driver were upgraded.

### 2024.12.26 -- Automatic deployment

- Deployment scripts in `auto_deploy/` for Ubuntu and macOS.

### Flux / SD3 / Custom Nodes Support

ComfyUI v0.45.1 supports Flux, Flux.2, Stable Diffusion 3.5, Qwen Image, Wan 2.2, and custom nodes. To use any model:

1. Upload models to the S3 models bucket following the `ComfyUI/models` directory structure
2. Use the corresponding workflow JSON via the API (see `test/` folder for examples)

