# efcore/

The `efcore` directory contains the core classes and interfaces for the EchoFrame processing pipeline. This includes the main pipeline controller and C/C++ interface for external bindings. The code is designed for modularity, extensibility, and integration with both GUI and CLI workflows.

## Directory Structure

### Files

- **echoframe_core.h / echoframe_core.cu**
  - Declares and implements the `EchoFrameCore` class, the main interface for the EchoFrame processing pipeline. Responsible for managing beamforming, PDI processing, and storage. Handles initialization, processing of RF data, and output management.

- **echoframe_ci_interface.h / echoframe_ci_interface.cpp**
  - Declares and implements the C-compatible interface for EchoFrame, used for integration with Matlab MEX and Python bindings. Provides functions to create, destroy, and process EchoFrame objects, as well as to reinitialize storage and experiments, and update PDI thresholds.

- **time_tag_check.h / time_tag_check.cpp**
  - The verdict on the hardware time tags carried by Verasonics RF: whether every channel of an ensemble agrees on the tag of every event, whether time ever steps backwards, how long the longest step and the whole ensemble were, and how long the gap to the previous ensemble was. A mix of two ensembles, as a DMA race leaves, shows as a disagreement or a backward step; a stall of the sequencer shows as a long step, and where. Has no CUDA dependency.

- **time_tag_check_gpu.cuh / time_tag_check_gpu.cu**
  - Reads the tag of every event on every channel from the RF in device memory, the copy the beamformer uses, so a corruption during the host-to-device transfer shows too. About 0.2 to 0.3 ms on a 1.2 to 1.7 GB ensemble. `EchoFrameCore` launches it right after the transfer when `ReceiveSpec.hasTimeTags` is set, and collects the result after the PDI transfer, so it adds no wait.

- **tests/**, **benchmarks/**
  - `time_tag_check_test.cpp` judges synthetic ensembles without a GPU. `time_tag_check_gpu_test.cu` checks the kernel against a CPU reference (`time_tag_reference.h`) and needs a GPU. `time_tag_check_gpu_bench.cu` times it (`EF_BUILD_CHECKS`).

## Key Concepts

- **EchoFrameCore**: The central class that manages the entire processing pipeline, including beamforming, PDI, and storage.
- **C Interface**: The `echoframe_ci_interface` files provide a C-compatible API for use in Matlab and Python, enabling easy integration and scripting.

## Usage

- Use `EchoFrameCore` directly in C++ applications for full control over the processing pipeline.
- Use the C interface (`echoframe_ci_interface.h`) for integration with Matlab or Python.

## Notes

- The code is modular and designed for extensibility, supporting both batch and real-time workflows.