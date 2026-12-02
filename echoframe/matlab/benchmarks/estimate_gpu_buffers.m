function bd = estimate_gpu_buffers(ReceiveSpec, ReconSpec, PDISpec)
%ESTIMATE_GPU_BUFFERS  Bytes of GPU memory that echoframe_mex('init') allocates, per buffer.
% Used by check_gpu_memory_fit. It needs no GPU, so it can be tested without one.
%
%  BD = ESTIMATE_GPU_BUFFERS(ReceiveSpec, ReconSpec, PDISpec) returns a struct
%  with one field per buffer, in bytes, for the Fourier beamformer with the
%  covariance PDI path and no cropping:
%
%    rfRaw          int16 RF as received (RF_formatter.h, d_rfRaw)
%    rfFormatted    complex IQ copy of it, active channels only
%                   (RF_formatter.h, d_rfFormatted)
%    rfPadded       the same, padded to all channels, TGC-weighted and FFT'd over
%                   fast time in place (fourier_imaging.t.hpp, d_RFPadded)
%    rfFourier      the FFT over channels, kept apart so the padding stays zero
%                   (fourier_imaging.t.hpp, d_RFFourier)
%    bf             beamformed IQ for the ensemble
%    bmode          one B-mode frame
%    delayIndices, interpWeights   the Fourier beamforming tables
%    pdi            PDI output for every ensemble window
%    pdiScratch     complex reconstruction and magnitude of the beamformed IQ
%                   (pdi_class.cu, d_A_reconstructed and d_abs_A)
%    covariance     three N-by-N complex matrices of the covariance eigen solve
%                   (pdi_class.cu, d_cov, d_U_cov and d_VT_cov)
%
%  Not counted: the CUDA context and the library handles, about 0.45 GiB on an
%  RTX 5070, the cuFFT plan workspace, and the host-side pinned buffers.
%  check_gpu_memory_fit covers the first two with its safety margin.
%
%  The buffers, plus that context, reproduce the memory held by the MATLAB process
%  after init to within 64 MiB for 5 to 30 angles and 100 to 250 repeats at 256 IQ
%  samples, 128 channels and a 256-by-256 grid (tests/verify_gpu_memory_estimate.m).
%
%  See also CHECK_GPU_MEMORY_FIT.

nFastTime = double(ReceiveSpec.nSamplesIQ);
nChannels = double(ReceiveSpec.nChannels);
nTX       = double(ReceiveSpec.nTransmissions);
nRepeats  = double(ReceiveSpec.nRepeats);

% Channels with a transducer element behind them. They are fewer than nChannels
% when the probe has fewer elements than the system has channels.
nActive = nChannels;
if isfield(ReceiveSpec, 'nElements') && ~isempty(ReceiveSpec.nElements)
    nActive = double(ReceiveSpec.nElements);
end

% Stored samples per event: twice the IQ samples. nSamples is a field of a
% validated ReceiveSpec, but not of every spec this is handed.
nSamples = 2 * nFastTime;
if isfield(ReceiveSpec, 'nSamples') && ~isempty(ReceiveSpec.nSamples)
    nSamples = double(ReceiveSpec.nSamples);
end

nz = double(ReconSpec.nz);
nx = double(ReconSpec.nx);
ensembleSize = double(PDISpec.ensembleSize);

I2  = 2; % int16
BF2 = 8; % float2
F4  = 4; % float
I4  = 4; % int32

bd.rfRaw         = nSamples * nTX * nRepeats * nChannels * I2;
bd.rfFormatted   = nFastTime * nTX * nRepeats * nActive * BF2;
bd.rfPadded      = nFastTime * nTX * nRepeats * nChannels * BF2;
bd.rfFourier     = bd.rfPadded;
bd.bf            = nz * nx * nRepeats * BF2;
bd.bmode         = nz * nx * F4;
bd.delayIndices  = nFastTime * nChannels * nTX * I4;
bd.interpWeights = nFastTime * nChannels * nTX * BF2;

nEns = max(0, floor((nRepeats - ensembleSize) / double(PDISpec.shiftSize)) + 1);
bd.pdi        = nz * nx * nEns * F4;
bd.pdiScratch = nz * nx * ensembleSize * (BF2 + F4);
bd.covariance = 3 * ensembleSize^2 * BF2;
end
