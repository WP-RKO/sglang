#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CI_DIR="$ROOT/docker/ci"
VERSIONS_FILE="$CI_DIR/versions.env"

source "$VERSIONS_FILE"

BUILD_ENGINE="${BUILD_ENGINE:-docker}"
PUSH="${PUSH:-0}"
FORCE="${FORCE:-0}"
NO_CACHE="${NO_CACHE:-0}"
TAG="${TAG:-}"
BUILDER_IMAGE="${BUILDER_IMAGE:-}"
BUILDER_TAG="${BUILDER_TAG:-}"
RELEASE_IMAGE_REPO="${RELEASE_IMAGE_REPO:-}"
H20_3E="${H20_3E:-0}"
SKIP_ROUTER="${SKIP_ROUTER:-0}"
SGLANG_BUILD_RUST_EXTS="${SGLANG_BUILD_RUST_EXTS:-all}"
SGLANG_BUILD_URL="${SGLANG_BUILD_URL:-}"
SGLANG_BUILD_COMMIT="${SGLANG_BUILD_COMMIT:-$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)}"
HARBOR_USER="${HARBOR_USER:-}"
HARBOR_PASSWORD="${HARBOR_PASSWORD:-}"

for _var in HARBOR_REGISTRY HARBOR_USER HARBOR_PASSWORD MOONCAKE_FORK_COMMIT \
    MOONCAKE_FORK_WHEEL_URL MOONCAKE_FORK_WHEEL_FILE CRATES_VENDOR_TAG \
    CRATES_VENDOR_TAR CRATES_VENDOR_TAR_URL; do
    _val="${!_var:-}"
    case "$_val" in
        '$('*) printf -v "$_var" '%s' "" ;;
    esac
done

log() { printf '[build.sh] %s\n' "$*" >&2; }
die() { printf '[build.sh] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
Usage: docker/ci/build.sh <command> [options]

Commands:
  check     Validate versions.env, Dockerfile parity, and kaniko-safe thin file
  builder   Build L1 dependency image (docker/Dockerfile --target framework)
  router    Build and stage the sgl-router binary for L2
  release   Build L2 source image (docker/Dockerfile.thin)
  h20       Build the H20-3e alias/config overlay on an existing image
  all       check + builder + router + release
  clean     Remove staged wheels, vendor tarball, router binary, and tag files
  print-config

Options:
  --push                 Push images to the configured registry
  --force                Rebuild even if a cached image/artifact exists
  --no-cache             Pass --no-cache to the image build
  --kaniko               Use kaniko executor for image builds
  --h20-3e               Release with SGLANG_KERNEL_CONFIG_DEVICE_NAME=NVIDIA_H20
  --tag <tag>            Release image tag
  --image <repo>         Release image repository override
  --builder-image <ref>  Use an explicit L1 builder image reference
  --builder-tag <tag>    Override computed builder fingerprint tag
  --skip-router          Do not build/stage sgl-router in release
  --no-rust-exts         Install thin image with SGLANG_BUILD_RUST_EXTS=none

Environment overrides come from docker/ci/versions.env (HARBOR_REGISTRY,
HARBOR_USER, HARBOR_PASSWORD, MOONCAKE_FORK_COMMIT, MOONCAKE_FORK_WHEEL_URL,
MOONCAKE_FORK_WHEEL_FILE, CRATES_VENDOR_TAG, CRATES_VENDOR_TAR, etc.).
USAGE
}

L1_KEYS=(
    CUDA_VERSION CUDA_IMAGE PYTHON_VERSION UV_VERSION BUILD_TYPE
    SGL_KERNEL_VERSION GDRCOPY_VERSION SGL_NCCL_VERSION FLASHINFER_VERSION
    INSTALL_FLASHINFER_JIT_CACHE MOONCAKE_VERSION MSCCLPP_VERSION
    HPC_OPS_COMMIT HALOPS_VERSION HALOPS_INDEX_URL MSA_COMMIT
    ENABLE_SGL_NVIDIA_MEGA EFA_INSTALLER_VERSION EFA_INSTALLER_SHA256
    GITHUB_ARTIFACTORY
)

builder_repo() {
    if [ -n "$BUILDER_IMAGE_REPO" ]; then
        printf '%s' "$BUILDER_IMAGE_REPO"
    elif [ -n "$HARBOR_REGISTRY" ]; then
        printf '%s/%s/sglang-builder' "${HARBOR_REGISTRY%/}" "$HARBOR_PROJECT"
    else
        printf 'local/sglang-builder'
    fi
}

release_repo() {
    if [ -n "$RELEASE_IMAGE_REPO" ]; then
        printf '%s' "$RELEASE_IMAGE_REPO"
    elif [ -n "$HARBOR_REGISTRY" ]; then
        printf '%s/%s/sglang' "${HARBOR_REGISTRY%/}" "$HARBOR_PROJECT"
    else
        printf 'local/sglang'
    fi
}

compute_builder_tag() {
    if [ -n "$BUILDER_TAG" ]; then
        printf '%s' "$BUILDER_TAG"
        return
    fi
    local key value
    {
        echo "schema=1"
        for key in "${L1_KEYS[@]}"; do
            value="${!key:-}"
            echo "${key}=${value}"
        done
        echo "dockerfile=$(sha256sum "$ROOT/docker/Dockerfile" | awk '{print $1}')"
        echo "efa=$(sha256sum "$ROOT/scripts/install_efa.sh" | awk '{print $1}')"
    } | sha256sum | awk '{print substr($1, 1, 16)}'
}

compute_router_tag() {
    {
        echo "schema=1"
        echo "dockerfile=$(sha256sum "$ROOT/docker/Dockerfile" | awk '{print $1}')"
        (
            cd "$ROOT"
            find sgl-router rust -type f \
                ! -path '*/target/*' ! -path '*/.git/*' ! -name '*.pyc' \
                -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
        )
    } | sha256sum | awk '{print substr($1, 1, 16)}'
}

harbor_login() {
    if [ -z "$HARBOR_REGISTRY" ] || [ -z "$HARBOR_USER" ] || [ -z "$HARBOR_PASSWORD" ]; then
        return 0
    fi
    if ! command -v docker >/dev/null 2>&1; then
        log "docker not available; skipping Harbor login"
        return 0
    fi
    if printf '%s' "$HARBOR_PASSWORD" | docker login "${HARBOR_REGISTRY%/}" \
        -u "$HARBOR_USER" --password-stdin >/dev/null 2>&1; then
        log "Harbor login succeeded for ${HARBOR_REGISTRY}"
    else
        log "WARNING: Harbor login failed (non-fatal; continuing with existing credentials)"
    fi
}

run_image_build() {
    local dockerfile="$1"
    local tag="$2"
    local target="$3"
    shift 3
    local args=("$@")

    if [ "$BUILD_ENGINE" = "kaniko" ]; then
        local executor="${KANIKO_EXECUTOR:-/kaniko/executor}"
        [ -x "$executor" ] || die "kaniko executor not found at $executor"
        local kargs=(
            --context "dir://$ROOT"
            --dockerfile "$ROOT/$dockerfile"
            --destination "$tag"
        )
        [ -n "$target" ] && kargs+=(--target "$target")
        [ "$NO_CACHE" = "1" ] && kargs+=(--no-cache)
        if [ "$PUSH" != "1" ]; then
            kargs+=(--no-push)
        fi
        "$executor" "${kargs[@]}" "${args[@]}"
        return 0
    fi

    command -v docker >/dev/null 2>&1 || die "docker is required for BUILD_ENGINE=docker"
    local dargs=(-f "$ROOT/$dockerfile" -t "$tag")
    [ -n "$target" ] && dargs+=(--target "$target")
    [ "$NO_CACHE" = "1" ] && dargs+=(--no-cache)
    docker build "${dargs[@]}" "${args[@]}" "$ROOT"
    if [ "$PUSH" = "1" ]; then
        docker push "$tag"
    fi
}

resolve_cuda_image() {
    local image="$CUDA_IMAGE"
    if [ "$image" = "nvidia/cuda" ] && [ -n "$HARBOR_REGISTRY" ] \
        && command -v docker >/dev/null 2>&1; then
        local candidate="${HARBOR_REGISTRY%/}/${HARBOR_BASE_PROJECT}/nvidia/cuda:${CUDA_VERSION}-cudnn-devel-ubuntu24.04"
        if docker pull "$candidate" >/dev/null 2>&1; then
            log "Using Harbor base image: $candidate"
            image="$candidate"
        else
            log "Harbor base image unavailable ($candidate); falling back to $image"
        fi
    fi
    printf '%s' "$image"
}

stage_router() {
    local router_tag dest marker tmp_dir
    router_tag="$(compute_router_tag)"
    dest="$CI_DIR/staged/router/sgl-router"
    marker="$CI_DIR/staged/router/.tag"

    if [ "$FORCE" != "1" ] && [ -x "$dest" ] && [ -f "$marker" ] \
        && [ "$(cat "$marker")" = "$router_tag" ]; then
        log "Router artifact is up to date ($router_tag)"
        return 0
    fi

    command -v docker >/dev/null 2>&1 || die "docker is required to build the router artifact"
    log "Building sgl-router artifact ($router_tag)"
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/sgl-router-out.XXXXXX")"

    local common_args=(
        --build-arg "CUDA_IMAGE=${EFFECTIVE_CUDA_IMAGE:-$CUDA_IMAGE}"
        --build-arg "CUDA_VERSION=$CUDA_VERSION"
        --build-arg "UBUNTU_MIRROR=$UBUNTU_MIRROR"
        --build-arg "PIP_DEFAULT_INDEX=$PIP_DEFAULT_INDEX"
        --build-arg "PIP_TRUSTED_HOST=$PIP_TRUSTED_HOST"
        --build-arg "GITHUB_ARTIFACTORY=$GITHUB_ARTIFACTORY"
        --build-arg "RUSTUP_DIST_SERVER=$RUSTUP_DIST_SERVER"
        --build-arg "RUSTUP_UPDATE_ROOT=$RUSTUP_UPDATE_ROOT"
        --build-arg "CRATES_MIRROR=$CRATES_MIRROR"
    )

    if docker buildx version >/dev/null 2>&1; then
        docker buildx build \
            --target router_bin \
            -f "$ROOT/docker/Dockerfile" \
            --output "type=local,dest=$tmp_dir" \
            "${common_args[@]}" \
            "$ROOT"
        [ -x "$tmp_dir/sgl-router-bin" ] || die "router_bin stage did not produce sgl-router-bin"
        install -D -m 0755 "$tmp_dir/sgl-router-bin" "$dest"
    else
        local tmp_tag="sgl-router-artifact:${router_tag}"
        docker build --target router_bin -t "$tmp_tag" -f "$ROOT/docker/Dockerfile" \
            "${common_args[@]}" "$ROOT"
        local cid
        cid="$(docker create "$tmp_tag")"
        docker cp "$cid:/sgl-router-bin" "$dest"
        docker rm "$cid" >/dev/null
        docker rmi "$tmp_tag" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp_dir"
    "$dest" --version
    printf '%s\n' "$router_tag" > "$marker"
    log "Staged $dest ($router_tag)"
}

stage_mooncake_wheel() {
    local wheel_dir="$CI_DIR/staged/mooncake"
    mkdir -p "$wheel_dir"

    if [ -n "$MOONCAKE_FORK_WHEEL_FILE" ]; then
        [ -f "$MOONCAKE_FORK_WHEEL_FILE" ] || die "MOONCAKE_FORK_WHEEL_FILE not found: $MOONCAKE_FORK_WHEEL_FILE"
        find "$wheel_dir" -maxdepth 1 -name '*.whl' -delete
        cp "$MOONCAKE_FORK_WHEEL_FILE" "$wheel_dir/"
        log "Staged Mooncake fork wheel from file"
    elif [ -n "$MOONCAKE_FORK_WHEEL_URL" ]; then
        find "$wheel_dir" -maxdepth 1 -name '*.whl' -delete
        local whl_name
        whl_name="$(basename "${MOONCAKE_FORK_WHEEL_URL%%\?*}")"
        case "$whl_name" in
            *.whl) ;;
            *) whl_name="mooncake_transfer_engine_cuda13-fork.whl" ;;
        esac
        curl --retry 5 --retry-delay 5 -fsSL \
            -o "$wheel_dir/$whl_name" "$MOONCAKE_FORK_WHEEL_URL" \
            || die "failed to download Mooncake fork wheel: $MOONCAKE_FORK_WHEEL_URL"
        log "Downloaded Mooncake fork wheel"
    fi

    if ls "$wheel_dir"/*.whl >/dev/null 2>&1; then
        if [ -z "$MOONCAKE_FORK_COMMIT" ]; then
            log "WARNING: Mooncake fork wheel present but MOONCAKE_FORK_COMMIT is empty"
        fi
    elif [ -n "$MOONCAKE_FORK_COMMIT" ]; then
        log "WARNING: MOONCAKE_FORK_COMMIT set but no Mooncake fork wheel staged; keeping PyPI Mooncake"
    fi
}

stage_crates_vendor() {
    local vendor_dir="$CI_DIR/staged/vendor"
    mkdir -p "$vendor_dir"
    local dest="$vendor_dir/crates-vendor.tar.gz"
    if [ -n "$CRATES_VENDOR_TAR" ]; then
        [ -f "$CRATES_VENDOR_TAR" ] || die "CRATES_VENDOR_TAR not found: $CRATES_VENDOR_TAR"
        cp "$CRATES_VENDOR_TAR" "$dest"
        log "Staged crates vendor tarball from file"
    elif [ -n "$CRATES_VENDOR_TAR_URL" ]; then
        curl --retry 5 --retry-delay 5 -fsSL -o "$dest" "$CRATES_VENDOR_TAR_URL" \
            || die "failed to download crates vendor tarball"
        log "Downloaded crates vendor tarball"
    fi
    if [ -z "${EFFECTIVE_CRATES_VENDOR_TAG:-}" ] && [ -f "$dest" ]; then
        EFFECTIVE_CRATES_VENDOR_TAG="${CRATES_VENDOR_TAG:-$(sha256sum "$dest" | awk '{print substr($1, 1, 12)}')}"
    else
        EFFECTIVE_CRATES_VENDOR_TAG="${CRATES_VENDOR_TAG:-}"
    fi
}

cmd_check() {
    bash -n "$VERSIONS_FILE" || die "versions.env has a syntax error"
    bash -n "$ROOT/docker/ci/build.sh" || die "build.sh has a syntax error"

    local pairs=(
        "CUDA_VERSION:CUDA_VERSION"
        "CUDA_IMAGE:CUDA_IMAGE"
        "PYTHON_VERSION:PYTHON_VERSION"
        "UV_VERSION:UV_VERSION"
        "BUILD_TYPE:BUILD_TYPE"
        "SGL_KERNEL_VERSION:SGL_KERNEL_VERSION"
        "GDRCOPY_VERSION:GDRCOPY_VERSION"
        "SGL_NCCL_VERSION:SGL_NCCL_VERSION"
        "FLASHINFER_VERSION:FLASHINFER_VERSION"
        "MOONCAKE_VERSION:MOONCAKE_VERSION"
        "MSCCLPP_VERSION:MSCCLPP_VERSION"
        "HPC_OPS_COMMIT:HPC_OPS_COMMIT"
        "HALOPS_VERSION:HALOPS_VERSION"
        "HALOPS_INDEX_URL:HALOPS_INDEX_URL"
        "MSA_COMMIT:MSA_COMMIT"
        "ENABLE_SGL_NVIDIA_MEGA:ENABLE_SGL_NVIDIA_MEGA"
        "EFA_INSTALLER_VERSION:EFA_INSTALLER_VERSION"
        "EFA_INSTALLER_SHA256:EFA_INSTALLER_SHA256"
        "GITHUB_ARTIFACTORY:GITHUB_ARTIFACTORY"
    )
    local pair key arg envval default
    for pair in "${pairs[@]}"; do
        key="${pair%%:*}"
        arg="${pair##*:}"
        envval="${!key:-}"
        default="$(sed -n "s/^ARG ${arg}=//p" "$ROOT/docker/Dockerfile" | head -n 1)"
        if [ -z "$default" ]; then
            die "Dockerfile ARG ${arg} has no default; add it or update cmd_check"
        fi
        if [ "$default" != "$envval" ]; then
            die "version drift for ${key}: versions.env='${envval}' Dockerfile default='${default}'"
        fi
    done

    [ -f "$ROOT/docker/Dockerfile.thin" ] || die "missing docker/Dockerfile.thin"
    [ -f "$ROOT/docker/h20-3e.Dockerfile" ] || die "missing docker/h20-3e.Dockerfile"
    if grep -q -- '--mount=' "$ROOT/docker/Dockerfile.thin"; then
        die "docker/Dockerfile.thin uses BuildKit RUN mounts and is not kaniko-compatible"
    fi
    if [ -n "$MOONCAKE_FORK_COMMIT" ] \
        && ! printf '%s' "$MOONCAKE_FORK_COMMIT" | grep -Eq '^[0-9a-fA-F]{7,40}$'; then
        die "MOONCAKE_FORK_COMMIT must be a git commit hash"
    fi

    log "versions.env / Dockerfile parity OK"
    log "builder tag: $(compute_builder_tag)"
    log "router tag:  $(compute_router_tag)"
    log "release repo: $(release_repo)"
    log "thin file: kaniko-safe"
}

cmd_builder() {
    harbor_login
    EFFECTIVE_CUDA_IMAGE="$(resolve_cuda_image)"
    local tag ref repo
    tag="$(compute_builder_tag)"
    if [ -n "$BUILDER_IMAGE" ]; then
        ref="$BUILDER_IMAGE"
    else
        repo="$(builder_repo)"
        ref="${repo}:${tag}"
    fi

    if [ "$FORCE" != "1" ] && [ "$BUILD_ENGINE" = "docker" ]; then
        if docker image inspect "$ref" >/dev/null 2>&1; then
            if [ "$PUSH" = "1" ]; then
                docker push "$ref"
            else
                log "Builder image already exists locally: $ref"
            fi
            return 0
        fi
        if docker pull "$ref" >/dev/null 2>&1; then
            log "Using existing builder image from registry: $ref"
            return 0
        fi
    fi

    log "Building L1 builder image: $ref"
    local args=(
        --build-arg "CUDA_IMAGE=$EFFECTIVE_CUDA_IMAGE"
        --build-arg "CUDA_VERSION=$CUDA_VERSION"
        --build-arg "PYTHON_VERSION=$PYTHON_VERSION"
        --build-arg "UV_VERSION=$UV_VERSION"
        --build-arg "BUILD_TYPE=$BUILD_TYPE"
        --build-arg "BRANCH_TYPE=remote"
        --build-arg "USE_LATEST_SGLANG=0"
        --build-arg "SGL_KERNEL_VERSION=$SGL_KERNEL_VERSION"
        --build-arg "GDRCOPY_VERSION=$GDRCOPY_VERSION"
        --build-arg "SGL_NCCL_VERSION=$SGL_NCCL_VERSION"
        --build-arg "FLASHINFER_VERSION=$FLASHINFER_VERSION"
        --build-arg "INSTALL_FLASHINFER_JIT_CACHE=$INSTALL_FLASHINFER_JIT_CACHE"
        --build-arg "MOONCAKE_VERSION=$MOONCAKE_VERSION"
        --build-arg "MSCCLPP_VERSION=$MSCCLPP_VERSION"
        --build-arg "HPC_OPS_COMMIT=$HPC_OPS_COMMIT"
        --build-arg "HALOPS_VERSION=$HALOPS_VERSION"
        --build-arg "HALOPS_INDEX_URL=$HALOPS_INDEX_URL"
        --build-arg "MSA_COMMIT=$MSA_COMMIT"
        --build-arg "ENABLE_SGL_NVIDIA_MEGA=$ENABLE_SGL_NVIDIA_MEGA"
        --build-arg "EFA_INSTALLER_VERSION=$EFA_INSTALLER_VERSION"
        --build-arg "EFA_INSTALLER_SHA256=$EFA_INSTALLER_SHA256"
        --build-arg "GITHUB_ARTIFACTORY=$GITHUB_ARTIFACTORY"
        --build-arg "PIP_DEFAULT_INDEX=$PIP_DEFAULT_INDEX"
        --build-arg "PIP_TRUSTED_HOST=$PIP_TRUSTED_HOST"
        --build-arg "UBUNTU_MIRROR=$UBUNTU_MIRROR"
        --build-arg "RUSTUP_DIST_SERVER=$RUSTUP_DIST_SERVER"
        --build-arg "RUSTUP_UPDATE_ROOT=$RUSTUP_UPDATE_ROOT"
        --build-arg "CRATES_MIRROR=$CRATES_MIRROR"
    )
    run_image_build "docker/Dockerfile" "$ref" "framework" "${args[@]}"
    log "Built builder image: $ref"
}

cmd_router() {
    harbor_login
    EFFECTIVE_CUDA_IMAGE="$(resolve_cuda_image)"
    stage_router
}

default_release_tag() {
    local short
    if [ -n "$TAG" ]; then
        printf '%s' "$TAG"
        return
    fi
    if [ "$SGLANG_BUILD_COMMIT" = "unknown" ]; then
        short="local"
    else
        short="$(printf '%s' "$SGLANG_BUILD_COMMIT" | cut -c1-8)"
    fi
    printf 'thin-%s' "$short"
    if [ "$H20_3E" = "1" ]; then
        printf '%s' "-h20-3e"
    fi
}

cmd_release() {
    harbor_login
    EFFECTIVE_CUDA_IMAGE="$(resolve_cuda_image)"

    local builder_ref
    if [ -n "$BUILDER_IMAGE" ]; then
        builder_ref="$BUILDER_IMAGE"
    else
        local btag brepo
        btag="$(compute_builder_tag)"
        brepo="$(builder_repo)"
        builder_ref="${brepo}:${btag}"
        if [ "$BUILD_ENGINE" = "docker" ]; then
            if ! docker image inspect "$builder_ref" >/dev/null 2>&1; then
                if ! docker pull "$builder_ref" >/dev/null 2>&1; then
                    cmd_builder
                fi
            fi
        else
            cmd_builder
        fi
    fi

    stage_mooncake_wheel
    stage_crates_vendor
    if [ "$SKIP_ROUTER" != "1" ] && [ "$BUILD_ENGINE" = "docker" ]; then
        stage_router
    elif [ "$SKIP_ROUTER" != "1" ] && [ ! -x "$CI_DIR/staged/router/sgl-router" ]; then
        log "WARNING: router artifact not staged; kaniko build will not include sgl-router"
    fi

    local tag repo ref kernel_device
    tag="$(default_release_tag)"
    repo="$(release_repo)"
    ref="${repo}:${tag}"
    kernel_device="$KERNEL_CONFIG_DEVICE_NAME"
    if [ "$H20_3E" = "1" ] && [ -z "$kernel_device" ]; then
        kernel_device="NVIDIA_H20"
    fi

    log "Building L2 thin image: $ref"
    local args=(
        --build-arg "BUILDER_IMAGE=$builder_ref"
        --build-arg "BUILD_TYPE=$BUILD_TYPE"
        --build-arg "CRATES_MIRROR=$CRATES_MIRROR"
        --build-arg "SGLANG_BUILD_RUST_EXTS=$SGLANG_BUILD_RUST_EXTS"
        --build-arg "MOONCAKE_FORK_COMMIT=$MOONCAKE_FORK_COMMIT"
        --build-arg "CRATES_VENDOR_TAG=${EFFECTIVE_CRATES_VENDOR_TAG:-$CRATES_VENDOR_TAG}"
        --build-arg "KERNEL_CONFIG_DEVICE_NAME=$kernel_device"
        --build-arg "MC_EP_IDLE_TIMEOUT_SECS=$MC_EP_IDLE_TIMEOUT_SECS"
        --build-arg "MC_RDMA_NOTIFY_ENABLED=$MC_RDMA_NOTIFY_ENABLED"
        --build-arg "SGLANG_BUILD_COMMIT=$SGLANG_BUILD_COMMIT"
        --build-arg "SGLANG_BUILD_URL=$SGLANG_BUILD_URL"
        --build-arg "SGLANG_IMAGE_TAG=$tag"
    )
    run_image_build "docker/Dockerfile.thin" "$ref" "" "${args[@]}"
    log "Built thin image: $ref"
}

cmd_h20() {
    harbor_login
    local base tag repo ref kernel_device
    base="${H20_BASE_IMAGE:-}"
    if [ -z "$base" ]; then
        tag="$(default_release_tag)"
        repo="$(release_repo)"
        base="${repo}:${tag}"
    fi
    if [[ "$base" == *:* ]]; then
        repo="${base%:*}"
        tag="${base##*:}"
    else
        repo="$base"
        tag="latest"
    fi
    ref="${repo}:${tag}-h20-3e"
    kernel_device="${KERNEL_CONFIG_DEVICE_NAME:-NVIDIA_H20}"
    log "Building H20-3e overlay: $ref (base=$base, alias=$kernel_device)"
    run_image_build "docker/h20-3e.Dockerfile" "$ref" "" \
        --build-arg "BASE_IMAGE=$base" \
        --build-arg "KERNEL_CONFIG_DEVICE_NAME=$kernel_device" \
        --build-arg "SGLANG_BUILD_COMMIT=$SGLANG_BUILD_COMMIT" \
        --build-arg "SGLANG_IMAGE_TAG=${tag}-h20-3e"
}

cmd_clean() {
    find "$CI_DIR/staged/mooncake" -maxdepth 1 -name '*.whl' -delete
    rm -f "$CI_DIR/staged/vendor/crates-vendor.tar.gz"
    rm -f "$CI_DIR/staged/router/sgl-router" "$CI_DIR/staged/router/.tag"
    log "Cleaned staged L2 artifacts"
}

cmd_print_config() {
    printf 'builder_image=%s:%s\n' "$(builder_repo)" "$(compute_builder_tag)"
    printf 'router_tag=%s\n' "$(compute_router_tag)"
    printf 'release_image=%s:%s\n' "$(release_repo)" "$(default_release_tag)"
    printf 'cuda_image=%s\n' "${EFFECTIVE_CUDA_IMAGE:-$(resolve_cuda_image)}"
}

main() {
    local command="${1:-help}"
    if [ $# -gt 0 ]; then
        shift
    fi
    while [ $# -gt 0 ]; do
        case "$1" in
            --push) PUSH=1 ;;
            --force) FORCE=1 ;;
            --no-cache) NO_CACHE=1 ;;
            --kaniko) BUILD_ENGINE=kaniko ;;
            --docker) BUILD_ENGINE=docker ;;
            --h20-3e) H20_3E=1 ;;
            --tag) [ $# -ge 2 ] || die "--tag requires a value"; TAG="$2"; shift ;;
            --image) [ $# -ge 2 ] || die "--image requires a value"; RELEASE_IMAGE_REPO="$2"; shift ;;
            --builder-image) [ $# -ge 2 ] || die "--builder-image requires a value"; BUILDER_IMAGE="$2"; shift ;;
            --builder-tag) [ $# -ge 2 ] || die "--builder-tag requires a value"; BUILDER_TAG="$2"; shift ;;
            --base-image) [ $# -ge 2 ] || die "--base-image requires a value"; H20_BASE_IMAGE="$2"; shift ;;
            --skip-router) SKIP_ROUTER=1 ;;
            --no-rust-exts) SGLANG_BUILD_RUST_EXTS=none ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown option: $1" ;;
        esac
        shift
    done

    case "$command" in
        check) cmd_check ;;
        builder) cmd_builder ;;
        router) cmd_router ;;
        release) cmd_release ;;
        h20) cmd_h20 ;;
        all) cmd_check; cmd_builder; cmd_router; cmd_release ;;
        clean) cmd_clean ;;
        print-config) cmd_print_config ;;
        help|-h|--help) usage ;;
        *) usage; die "unknown command: $command" ;;
    esac
}

main "$@"
