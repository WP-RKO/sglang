# syntax=docker/dockerfile:1
#
# Overlay for H20-3e deployments. The native CUDA device string does not match
# NVIDIA_H20 tuned configs, so pin the lookup alias and optionally install
# H20-3e-specific JSON files staged under docker/ci/h20-3e-configs/.

ARG BASE_IMAGE
FROM ${BASE_IMAGE}

ARG KERNEL_CONFIG_DEVICE_NAME=NVIDIA_H20
ARG SGLANG_BUILD_COMMIT=unknown
ARG SGLANG_IMAGE_TAG=local/sglang:h20-3e

ENV SGLANG_KERNEL_CONFIG_DEVICE_NAME=${KERNEL_CONFIG_DEVICE_NAME}

COPY docker/ci/h20-3e-configs/ /tmp/h20-3e-configs/
COPY docker/ci/install_h20_configs.py /tmp/install_h20_configs.py

RUN python3 /tmp/install_h20_configs.py \
    && rm -rf /tmp/h20-3e-configs /tmp/install_h20_configs.py \
    && python3 -c "import sglang; print('H20-3e overlay smoke ok:', sglang.__file__)"

LABEL org.opencontainers.image.revision="${SGLANG_BUILD_COMMIT}" \
      org.opencontainers.image.version="${SGLANG_IMAGE_TAG}" \
      ai.sglang.build.commit="${SGLANG_BUILD_COMMIT}" \
      ai.sglang.image.tag="${SGLANG_IMAGE_TAG}" \
      ai.sglang.h20.alias="${KERNEL_CONFIG_DEVICE_NAME}"

CMD ["/bin/bash"]
