#!/bin/bash
# ComfyUI-on-EKS deployment. Fails loudly on version mismatch, credential failure,
# or unresolvable stack names. See lib.sh for preflight and get_stacks_names logic.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"
source "$SCRIPT_DIR/lib.sh"

cdk_deploy_eks_cluster() {
    echo "==== Start deploying EKS Cluster ===="
    cd "$CDK_DIR" && "$CDK" deploy "$EKS_CLUSTER_STACK" --require-approval never
    if [ $? -ne 0 ]; then
        echo "CDK deploy failed"
        exit 1
    fi
    echo "==== Finish deploying EKS Cluster ===="
}

prepare_eks_env() {
    echo "==== Start preparing EKS environment ===="

    # Configure kubectl
    ComfyuiClusterConfigCommand=$(aws cloudformation describe-stacks --stack-name "$EKS_CLUSTER_STACK" --query "Stacks[0].Outputs[?contains(OutputKey, 'ConfigCommand')].OutputValue" --output text)
    if [ -z "$ComfyuiClusterConfigCommand" ] || [ "$ComfyuiClusterConfigCommand" = "None" ]; then
        echo "FATAL: could not resolve the kubeconfig ConfigCommand output from $EKS_CLUSTER_STACK"
        exit 1
    fi
    eval "$ComfyuiClusterConfigCommand"

    # Enable API auth mode so we can add access entries
    authenticationMode=$(aws eks describe-cluster --name "$EKS_CLUSTER_STACK" --query 'cluster.accessConfig.authenticationMode' --output text)
    if [ "$authenticationMode" != "API_AND_CONFIG_MAP" ]; then
        echo "Updating authentication mode to API_AND_CONFIG_MAP..."
        aws eks update-cluster-config --name "$EKS_CLUSTER_STACK" --access-config authenticationMode=API_AND_CONFIG_MAP
        while [ "$authenticationMode" != "API_AND_CONFIG_MAP" ]; do
            echo "  Waiting for auth mode update... current: $authenticationMode"
            sleep 10
            authenticationMode=$(aws eks describe-cluster --name "$EKS_CLUSTER_STACK" --query 'cluster.accessConfig.authenticationMode' --output text)
        done
    fi
    echo "authenticationMode=API_AND_CONFIG_MAP is ready"

    # Add current caller as cluster admin
    identity=$(aws sts get-caller-identity --query 'Arn' --output text --no-cli-pager)
    if [[ $identity == *"assumed-role"* ]]; then
        role_name=$(echo $identity | cut -d'/' -f2)
        account_id=$(echo $identity | cut -d':' -f5)
        identity="arn:aws:iam::$account_id:role/$role_name"
    fi
    echo "Adding access entry for: $identity"
    aws eks create-access-entry --cluster-name "$EKS_CLUSTER_STACK" --principal-arn $identity --type STANDARD --username comfyui-user 2>/dev/null || true
    aws eks associate-access-policy --cluster-name "$EKS_CLUSTER_STACK" --principal-arn $identity --access-scope type=cluster --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy 2>/dev/null || true

    # Verify kubectl works (retry: access-entry propagation can lag a few seconds)
    ready=0
    for attempt in $(seq 1 12); do
        if kubectl get svc &> /dev/null; then
            ready=1
            break
        fi
        echo "  kubectl not ready yet, waiting for access-entry propagation... (attempt ${attempt}/12)"
        sleep 10
    done
    if [ $ready -eq 1 ]; then
        echo "EKS environment is ready"
    else
        echo "EKS environment is not ready after access entry creation"
        exit 1
    fi
    echo "==== Finish preparing EKS environment ===="
}

upgrade_nodegroup_version() {
    echo "==== Start upgrading managed node group ===="
    CONTROL_PLANE_VERSION=$(aws eks describe-cluster --name "$EKS_CLUSTER_STACK" --query 'cluster.version' --output text)
    NODEGROUP_VERSION=$(aws eks describe-nodegroup --cluster-name "$EKS_CLUSTER_STACK" --nodegroup-name comfyui-on-eks-mng-lw --query 'nodegroup.version' --output text)

    echo "Control plane version: $CONTROL_PLANE_VERSION"
    echo "Node group version:    $NODEGROUP_VERSION"

    # Step through each minor version until node group matches control plane
    while [ "$NODEGROUP_VERSION" != "$CONTROL_PLANE_VERSION" ]; do
        MAJOR=$(echo $NODEGROUP_VERSION | cut -d. -f1)
        MINOR=$(echo $NODEGROUP_VERSION | cut -d. -f2)
        NEXT_MINOR=$((MINOR + 1))
        TARGET_VERSION="${MAJOR}.${NEXT_MINOR}"

        # Don't overshoot the control plane
        if [ "$NEXT_MINOR" -gt "$(echo $CONTROL_PLANE_VERSION | cut -d. -f2)" ]; then
            break
        fi

        echo "Upgrading node group: $NODEGROUP_VERSION -> $TARGET_VERSION"
        aws eks update-nodegroup-version \
            --cluster-name "$EKS_CLUSTER_STACK" \
            --nodegroup-name comfyui-on-eks-mng-lw \
            --kubernetes-version $TARGET_VERSION

        echo "  Waiting for node group upgrade to complete (this takes ~10-15 min, timeout 20 min)..."
        if ! timeout 1200 aws eks wait nodegroup-active --cluster-name "$EKS_CLUSTER_STACK" --nodegroup-name comfyui-on-eks-mng-lw; then
            echo "Node group upgrade to $TARGET_VERSION timed out or failed"
            exit 1
        fi

        NODEGROUP_VERSION=$(aws eks describe-nodegroup --cluster-name "$EKS_CLUSTER_STACK" --nodegroup-name comfyui-on-eks-mng-lw --query 'nodegroup.version' --output text)
        echo "  Node group now at: $NODEGROUP_VERSION"
    done

    echo "Node group is at $NODEGROUP_VERSION (matches control plane)"
    echo "==== Finish upgrading managed node group ===="
}

cdk_deploy_lambda() {
    echo "==== Start deploying Models (Lambda + S3) ===="
    cd "$CDK_DIR" && "$CDK" deploy "$LAMBDA_STACK" --require-approval never
    if [ $? -ne 0 ]; then
        echo "Lambda deploy failed"
        exit 1
    fi
    echo "==== Finish deploying Models ===="
}

cdk_deploy_s3() {
    echo "==== Start deploying S3 Storage ===="
    cd "$CDK_DIR" && "$CDK" deploy "$S3_STACK" --require-approval never
    if [ $? -ne 0 ]; then
        echo "S3 deploy failed"
        exit 1
    fi
    echo "==== Finish deploying S3 Storage ===="
}

upload_models_to_s3_tier1() {
    echo "==== Start downloading Tier 1 models via CodeBuild ===="
    cd $CDK_DIR/test && bash download_models_codebuild.sh $AWS_DEFAULT_REGION $AWS_PROFILE tier1
    if [ $? -ne 0 ]; then
        echo "Tier 1 model download failed - falling back to local download"
        cd $CDK_DIR/test && bash init_s3_for_models.sh $AWS_DEFAULT_REGION
    fi
    echo "==== Finish downloading Tier 1 models ===="
}

upload_models_to_s3_all() {
    echo "==== Start downloading all models via CodeBuild (background) ===="
    cd $CDK_DIR/test && bash download_models_codebuild.sh $AWS_DEFAULT_REGION $AWS_PROFILE all &
    echo "==== All models downloading in background ===="
}

cdk_deploy_ecr() {
    echo "==== Start deploying ECR + CodeBuild ===="
    cd "$CDK_DIR" && "$CDK" deploy "$ECR_STACK" --require-approval never
    if [ $? -ne 0 ]; then
        echo "ECR deploy failed"
        exit 1
    fi

    echo "==== Enabling Inspector2 enhanced ECR scanning ===="
    aws inspector2 enable --resource-types ECR --region $AWS_DEFAULT_REGION --profile $AWS_PROFILE 2>/dev/null || true
    aws ecr put-registry-scanning-configuration \
        --scan-type ENHANCED \
        --rules '[{"repositoryFilters":[{"filter":"*","filterType":"WILDCARD"}],"scanFrequency":"CONTINUOUS_SCAN"}]' \
        --region $AWS_DEFAULT_REGION --profile $AWS_PROFILE
    echo "==== Finish deploying ECR + CodeBuild ===="
}

build_and_push_comfyui_image() {
    echo "==== Start building and pushing ComfyUI image ===="
    cd $CDK_DIR/comfyui_image && bash build_and_push.sh $AWS_DEFAULT_REGION $AWS_PROFILE
    if [ $? -ne 0 ]; then
        echo "ComfyUI image build and push failed"
        exit 1
    fi
    echo "==== Finish building and pushing ComfyUI image ===="
}

verify_image_freshness() {
    echo "==== Verifying container image is fresh ===="
    MAX_AGE_HOURS=24
    IMAGE_PUSHED=$(aws ecr describe-images --repository-name comfyui-images --image-ids imageTag=latest \
        --query 'imageDetails[0].imagePushedAt' --output text --region $AWS_DEFAULT_REGION --profile $AWS_PROFILE 2>/dev/null)

    if [ -z "$IMAGE_PUSHED" ] || [ "$IMAGE_PUSHED" = "None" ]; then
        echo "ERROR: No container image found in ECR. Run build_and_push_comfyui_image first."
        exit 1
    fi

    IMAGE_EPOCH=$(date -d "$IMAGE_PUSHED" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%S" "$(echo $IMAGE_PUSHED | cut -d'+' -f1 | cut -d'.' -f1)" +%s 2>/dev/null)
    NOW_EPOCH=$(date +%s)
    AGE_HOURS=$(( (NOW_EPOCH - IMAGE_EPOCH) / 3600 ))

    if [ $AGE_HOURS -gt $MAX_AGE_HOURS ]; then
        echo "WARNING: Container image is ${AGE_HOURS}h old (max ${MAX_AGE_HOURS}h). Triggering rebuild..."
        build_and_push_comfyui_image
    else
        echo "Container image is fresh (${AGE_HOURS}h old)"
    fi
    echo "==== Image freshness verified ===="
}

deploy_karpenter() {
    echo "==== Start deploying Karpenter ===="
    # EC2 Spot launches need the AWSServiceRoleForEC2Spot service-linked role. In an account
    # that has never launched Spot it does not exist, and Karpenter is not allowed to create
    # it, so every Spot launch fails with AuthFailure.ServiceLinkedRoleCreationNotPermitted.
    if ! aws iam get-role --role-name AWSServiceRoleForEC2Spot > /dev/null 2>&1; then
        echo "Creating the EC2 Spot service-linked role"
        aws iam create-service-linked-role --aws-service-name spot.amazonaws.com > /dev/null
    fi
    kubectl delete -f "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml" --ignore-not-found
    KarpenterInstanceNodeRole=$(aws cloudformation describe-stacks --stack-name "$EKS_CLUSTER_STACK" --query 'Stacks[0].Outputs[?OutputKey==`KarpenterInstanceNodeRole`].OutputValue' --output text)
    sg_tag="eks-cluster-sg-ComfyUI-on-EKS-Cluster*"
    subnet_tag="ComfyUI-on-EKS-Cluster\/ComfyuiVPC\/private*"

    if [ -z "$KarpenterInstanceNodeRole" ]; then
        echo "KarpenterInstanceNodeRole is not set"
        exit 1
    fi

    # Create or reuse an instance profile for the Karpenter role.
    # This is owned by us (not Karpenter), so CFN can delete the role on teardown.
    INSTANCE_PROFILE_NAME="ComfyUI-Karpenter-${ACCOUNT_ID}-${AWS_DEFAULT_REGION}"
    if ! aws iam get-instance-profile --instance-profile-name "$INSTANCE_PROFILE_NAME" &>/dev/null; then
        echo "  Creating instance profile: $INSTANCE_PROFILE_NAME"
        aws iam create-instance-profile --instance-profile-name "$INSTANCE_PROFILE_NAME"
        aws iam add-role-to-instance-profile --instance-profile-name "$INSTANCE_PROFILE_NAME" --role-name "$KarpenterInstanceNodeRole"
        # Wait for IAM eventual consistency
        sleep 10
    else
        echo "  Instance profile already exists: $INSTANCE_PROFILE_NAME"
    fi

    echo "KarpenterInstanceNodeRole            : $KarpenterInstanceNodeRole"
    echo "Instance Profile                     : $INSTANCE_PROFILE_NAME"
    echo "securityGroupSelectorTerms tags Name : $sg_tag"
    echo "subnetSelectorTerms tags Name        : $subnet_tag"

    if [[ "$OSTYPE" == "linux-gnu"* ]]; then
        sed -i "s/instanceProfile: .*/instanceProfile: $INSTANCE_PROFILE_NAME/g" "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
        sed -i "s/Name: eks-cluster-sg-ComfyUI-on-EKS-Cluster.*/Name: $sg_tag/g" "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
        sed -i "s/Name: ComfyUI-on-EKS-Cluster\/ComfyuiVPC\/private.*/Name: $subnet_tag/g" "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
    elif [[ "$OSTYPE" == "darwin"* ]]; then
        sed -i '' "s/instanceProfile: .*/instanceProfile: $INSTANCE_PROFILE_NAME/g" "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
        sed -i '' "s/Name: eks-cluster-sg-ComfyUI-on-EKS-Cluster.*/Name: $sg_tag/g" "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
        sed -i '' "s/Name: ComfyUI-on-EKS-Cluster\/ComfyuiVPC\/private.*/Name: $subnet_tag/g" "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
    else
        echo "Unsupported OS: $OSTYPE"
        exit 1
    fi

    kubectl apply -f "$CDK_DIR/manifests/Karpenter/karpenter_v1.yaml"
    aws iam put-role-policy --role-name "$KarpenterInstanceNodeRole" --policy-name S3ModelsReadAccess --policy-document '{
        "Version": "2012-10-17",
        "Statement": [{
            "Effect": "Allow",
            "Action": ["s3:GetObject", "s3:ListBucket"],
            "Resource": [
                "arn:aws:s3:::comfyui-models-'$ACCOUNT_ID'-'$AWS_DEFAULT_REGION'",
                "arn:aws:s3:::comfyui-models-'$ACCOUNT_ID'-'$AWS_DEFAULT_REGION'/*"
            ]
        }]
    }'
    echo "==== Finish deploying Karpenter ===="
}

deploy_pod_identity() {
    echo "==== Start deploying Pod Identity for ComfyUI ===="
    POD_IDENTITY_ROLE_NAME=ComfyUI-PodIdentity-${ACCOUNT_ID}-${AWS_DEFAULT_REGION}

    # Create IAM role with Pod Identity trust policy
    aws iam create-role --role-name $POD_IDENTITY_ROLE_NAME --assume-role-policy-document '{
        "Version": "2012-10-17",
        "Statement": [{
            "Effect": "Allow",
            "Principal": { "Service": "pods.eks.amazonaws.com" },
            "Action": ["sts:AssumeRole", "sts:TagSession"]
        }]
    }' 2>/dev/null || true

    # NOTE: the foundation-model resource is region-wildcarded (arn:aws:bedrock:*::foundation-model/*)
    # on purpose. The Converse/Nova nodes use CROSS-REGION inference profiles (model ids prefixed
    # "us." e.g. us.amazon.nova-lite-v1:0), which fan out to the regional foundation-model ARNs of
    # several regions (us-east-1, us-east-2, us-west-2), not just the deploy region. Scoping
    # foundation-model to ${AWS_DEFAULT_REGION} alone caused AccessDeniedException on bedrock:InvokeModel
    # for a us-east-1 foundation-model ARN. Do not narrow this back to a single region.
    aws iam put-role-policy --role-name $POD_IDENTITY_ROLE_NAME --policy-name BedrockInvokeAccess --policy-document "{
        \"Version\": \"2012-10-17\",
        \"Statement\": [{
            \"Effect\": \"Allow\",
            \"Action\": [\"bedrock:InvokeModel\", \"bedrock:InvokeModelWithResponseStream\", \"bedrock:StartAsyncInvoke\", \"bedrock:GetAsyncInvoke\"],
            \"Resource\": [
                \"arn:aws:bedrock:*::foundation-model/*\",
                \"arn:aws:bedrock:*:${ACCOUNT_ID}:inference-profile/*\"
            ]
        }]
    }"

    # S3 write for the video-s3-sync sidecar (issue #28): the pod writes video output to a
    # local scratch dir (Mountpoint S3 can't do ffmpeg's .mp4 seeks) and syncs it here.
    # Scoped to the outputs bucket video/ prefix only.
    aws iam put-role-policy --role-name $POD_IDENTITY_ROLE_NAME --policy-name OutputsVideoS3Write --policy-document "{
        \"Version\": \"2012-10-17\",
        \"Statement\": [
            {
                \"Effect\": \"Allow\",
                \"Action\": [\"s3:PutObject\", \"s3:AbortMultipartUpload\"],
                \"Resource\": \"arn:aws:s3:::comfyui-outputs-${ACCOUNT_ID}-${AWS_DEFAULT_REGION}/video/*\"
            },
            {
                \"Effect\": \"Allow\",
                \"Action\": [\"s3:ListBucket\"],
                \"Resource\": \"arn:aws:s3:::comfyui-outputs-${ACCOUNT_ID}-${AWS_DEFAULT_REGION}\",
                \"Condition\": { \"StringLike\": { \"s3:prefix\": [\"video/*\"] } }
            }
        ]
    }"

    # Models bucket access for the auto-model-downloader. Pod Identity credentials replace
    # the node role inside the pod (IMDS hop limit 1 blocks the node role), so the pod needs
    # its own grant: read to fetch a missing model from S3, write to cache a model it fetched
    # from Hugging Face back to S3 (the S3 event Lambda then syncs it to every GPU node).
    aws iam put-role-policy --role-name $POD_IDENTITY_ROLE_NAME --policy-name ModelsS3ReadWrite --policy-document "{
        \"Version\": \"2012-10-17\",
        \"Statement\": [
            {
                \"Effect\": \"Allow\",
                \"Action\": [\"s3:GetObject\", \"s3:PutObject\", \"s3:AbortMultipartUpload\"],
                \"Resource\": \"arn:aws:s3:::comfyui-models-${ACCOUNT_ID}-${AWS_DEFAULT_REGION}/*\"
            },
            {
                \"Effect\": \"Allow\",
                \"Action\": [\"s3:ListBucket\"],
                \"Resource\": \"arn:aws:s3:::comfyui-models-${ACCOUNT_ID}-${AWS_DEFAULT_REGION}\"
            }
        ]
    }"

    # Create service account
    kubectl create serviceaccount comfyui-sa -n default 2>/dev/null || true

    # Create Pod Identity association
    POD_IDENTITY_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${POD_IDENTITY_ROLE_NAME}"
    aws eks create-pod-identity-association \
        --cluster-name $EKS_CLUSTER_STACK \
        --namespace default \
        --service-account comfyui-sa \
        --role-arn $POD_IDENTITY_ROLE_ARN 2>/dev/null || true

    echo "==== Finish deploying Pod Identity for ComfyUI ===="
}

deploy_s3_pv_pvc() {
    echo "==== Start deploying S3 PV/PVC ===="
    kubectl delete -f $CDK_DIR/manifests/PersistentVolume/ --ignore-not-found
    if [[ "$OSTYPE" == "linux-gnu"* ]]; then
        sed -i "s/REGION/$AWS_DEFAULT_REGION/g" $CDK_DIR/manifests/PersistentVolume/sd-outputs-s3.yaml
        sed -i "s/REGION/$AWS_DEFAULT_REGION/g" $CDK_DIR/manifests/PersistentVolume/sd-inputs-s3.yaml
        sed -i "s/ACCOUNT_ID/$ACCOUNT_ID/g" $CDK_DIR/manifests/PersistentVolume/sd-outputs-s3.yaml
        sed -i "s/ACCOUNT_ID/$ACCOUNT_ID/g" $CDK_DIR/manifests/PersistentVolume/sd-inputs-s3.yaml
    elif [[ "$OSTYPE" == "darwin"* ]]; then
        sed -i '' "s/REGION/$AWS_DEFAULT_REGION/g" $CDK_DIR/manifests/PersistentVolume/sd-outputs-s3.yaml
        sed -i '' "s/REGION/$AWS_DEFAULT_REGION/g" $CDK_DIR/manifests/PersistentVolume/sd-inputs-s3.yaml
        sed -i '' "s/ACCOUNT_ID/$ACCOUNT_ID/g" $CDK_DIR/manifests/PersistentVolume/sd-outputs-s3.yaml
        sed -i '' "s/ACCOUNT_ID/$ACCOUNT_ID/g" $CDK_DIR/manifests/PersistentVolume/sd-inputs-s3.yaml
    else
        echo "Unsupported OS: $OSTYPE"
        exit 1
    fi
    kubectl apply -f $CDK_DIR/manifests/PersistentVolume/
    if [ $? -ne 0 ]; then
        echo "S3 PV/PVC deploy failed"
        exit 1
    fi
    echo "==== Finish deploying S3 PV/PVC ===="
}


deploy_security_policies() {
    echo "==== Start deploying security policies ===="
    kubectl apply -f $CDK_DIR/manifests/PodSecurity/
    kubectl apply -f $CDK_DIR/manifests/NetworkPolicy/
    echo "==== Finish deploying security policies ===="
}

deploy_comfyui() {
    echo "==== Start deploying ComfyUI ===="
    kubectl delete -f $CDK_DIR/manifests/ComfyUI/ --ignore-not-found
    if [[ "$OSTYPE" == "linux-gnu"* ]]; then
        sed -i "s/ACCOUNT_ID/$ACCOUNT_ID/g" $CDK_DIR/manifests/ComfyUI/comfyui_deployment.yaml
        sed -i "s/REGION/$AWS_DEFAULT_REGION/g" $CDK_DIR/manifests/ComfyUI/comfyui_deployment.yaml
    elif [[ "$OSTYPE" == "darwin"* ]]; then
        sed -i '' "s/ACCOUNT_ID/$ACCOUNT_ID/g" $CDK_DIR/manifests/ComfyUI/comfyui_deployment.yaml
        sed -i '' "s/REGION/$AWS_DEFAULT_REGION/g" $CDK_DIR/manifests/ComfyUI/comfyui_deployment.yaml
    else
        echo "Unsupported OS: $OSTYPE"
        exit 1
    fi
    kubectl apply -f $CDK_DIR/manifests/ComfyUI/
    if [ $? -ne 0 ]; then
        echo "ComfyUI deploy failed"
        exit 1
    fi
    echo "==== Finish deploying ComfyUI ===="
}

configure_ssm_patching() {
    echo "==== Configuring SSM automated patching for EKS nodes ===="
    # Create or update a State Manager association that runs AWS-RunPatchBaseline (Install)
    # daily on all nodes in this cluster. Operation=Install with RebootOption=NoReboot
    # actually applies AL2023 security updates in place (not just scan) without disrupting
    # running GPU workloads; kernel-level CVEs that require a reboot are cleared by node
    # rotation (Karpenter expireAfter + managed node group AMI refresh). Targeting the
    # kubernetes.io/cluster/<name>=owned tag covers BOTH the managed node group and the
    # Karpenter GPU nodes (the old eks:cluster-name target missed the Karpenter nodes),
    # and auto-enrolls any node launched later. This is what NAWS/Mirador reports as
    # "Automated Patching Enabled" and is what clears the recurring OS_PATCHING findings.
    ASSOC_NAME="comfyui-eks-nodes-autopatch"
    EXISTING=$(aws ssm list-associations --profile $AWS_PROFILE --region $AWS_DEFAULT_REGION \
        --query "Associations[?AssociationName=='${ASSOC_NAME}'].AssociationId" --output text 2>/dev/null)

    if [ -n "$EXISTING" ] && [ "$EXISTING" != "None" ]; then
        echo "  SSM autopatch association already exists ($EXISTING) — skipping"
    else
        ASSOC_ID=$(aws ssm create-association \
            --name "AWS-RunPatchBaseline" \
            --association-name "$ASSOC_NAME" \
            --targets "Key=tag:kubernetes.io/cluster/${EKS_CLUSTER_STACK},Values=owned" \
            --parameters "Operation=Install,RebootOption=NoReboot" \
            --schedule-expression "cron(0 3 * * ? *)" \
            --sync-compliance "AUTO" \
            --apply-only-at-cron-interval \
            --profile $AWS_PROFILE --region $AWS_DEFAULT_REGION \
            --query 'AssociationDescription.AssociationId' --output text 2>&1)
        echo "  Created SSM autopatch association: $ASSOC_ID"
        echo "  Running initial patch install now..."
        aws ssm start-associations-once --association-ids "$ASSOC_ID" \
            --profile $AWS_PROFILE --region $AWS_DEFAULT_REGION 2>/dev/null || true
    fi
    echo "==== SSM automated patching configured ===="
}

wait_for_comfyui_ready() {
    echo "==== Waiting for ComfyUI pod to be ready ===="
    # On a fresh account the first GPU node must be provisioned by Karpenter, pull the
    # ~8 GB image and sync the Tier 1 models from S3. When g5/g6 capacity is short in the
    # region, Karpenter retries for a while before a node launches (observed: 34 min in
    # us-west-2), so allow 60 min. i counts seconds. --request-timeout stops a single
    # kubectl call from hanging the loop forever.
    i=0
    while [ "$(kubectl get pods -l app=comfyui --request-timeout=20s -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" != "True" ]; do
        if [ $i -gt 3600 ]; then
            echo "ComfyUI pod is not ready after 60min"
            kubectl get pods -l app=comfyui --request-timeout=20s -o wide
            echo "Recent Karpenter capacity events (InsufficientCapacityError = no GPU capacity yet):"
            kubectl get events --request-timeout=20s --sort-by=.lastTimestamp | grep -iE "InsufficientCapacity|NoCompatibleInstanceTypes|AuthFailure" | tail -5
            exit 1
        fi
        echo "  ComfyUI pod not ready yet, waiting... (${i}s)"
        sleep 5
        i=$((i+5))
    done
    echo "ComfyUI pod is running"
    echo "==== ComfyUI is ready ===="
}

cdk_deploy_cloudfront() {
    echo "==== Start deploying CloudFront ===="
    # CloudFront VPC origins cannot attach to subnets covered by VPC Block Public Access
    # (the VpcOrigin fails to stabilize and the stack rolls back after ~10 minutes).
    # Detect it up front instead of failing late. This script never changes the setting.
    BPA_MODE=$(aws ec2 describe-vpc-block-public-access-options --region $AWS_DEFAULT_REGION \
        --query "VpcBlockPublicAccessOptions.InternetGatewayBlockMode" --output text 2>/dev/null)
    if [ -n "$BPA_MODE" ] && [ "$BPA_MODE" != "off" ] && [ "$BPA_MODE" != "None" ]; then
        echo "WARNING: VPC Block Public Access is '$BPA_MODE' in this account/region, so CloudFront"
        echo "         VPC origins cannot be created. Skipping the CloudFront stack."
        echo "         ComfyUI is running behind the internal ALB. To reach it, either:"
        echo "           kubectl port-forward svc/comfyui-service 8848:8848   (then open http://localhost:8848)"
        echo "         or ask your account security owner whether a Block Public Access exclusion for the"
        echo "         VPC's private subnets is allowed, then run: cd $CDK_DIR && $CDK deploy $CLOUDFRONT_STACK"
        echo "==== Skipped CloudFront ===="
        return 0
    fi
    cd "$CDK_DIR" && "$CDK" deploy "$CLOUDFRONT_STACK" --require-approval never
    if [ $? -ne 0 ]; then
        echo "CloudFront deploy failed"
        exit 1
    fi
    CLOUDFRONT_URL=$(aws cloudformation describe-stacks --stack-name $CLOUDFRONT_STACK --query "Stacks[0].Outputs[?OutputKey=='cloudFrontEntryUrl'].OutputValue" --output text 2>/dev/null)
    if [ -z "$CLOUDFRONT_URL" ] || [ "$CLOUDFRONT_URL" = "None" ]; then
        echo "WARNING: could not resolve CloudFront URL from stack outputs ($CLOUDFRONT_STACK)"
    else
        echo "CloudFront URL: https://$CLOUDFRONT_URL"
    fi
    echo "==== Finish deploying CloudFront ===="
}

# ====== Activate NVM & CDK ====== #
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"

# ====== Deploy all stacks in order ====== #
start_time=$(date +%s)
preflight_checks
get_stacks_names
cdk_deploy_eks_cluster
prepare_eks_env
upgrade_nodegroup_version
cdk_deploy_lambda
cdk_deploy_s3
cdk_deploy_ecr
upload_models_to_s3_tier1
upload_models_to_s3_all
build_and_push_comfyui_image
deploy_karpenter
deploy_pod_identity
deploy_s3_pv_pvc
deploy_security_policies
configure_ssm_patching
verify_image_freshness
deploy_comfyui
wait_for_comfyui_ready
cdk_deploy_cloudfront
end_time=$(date +%s)
elapsed=$((end_time-start_time))
echo ""
echo "=========================================="
echo "  Deployment complete! (${elapsed}s)"
echo "=========================================="
echo ""
echo "Access ComfyUI via the CloudFront URL above (or the port-forward command if CloudFront was skipped)."
echo "Note: Enable Bedrock model access in the console for the models you want to use."
