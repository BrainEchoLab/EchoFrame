% verify_gpu_memory_estimate - The GPU memory estimate against what EchoFrame really held.
%
% estimate_gpu_buffers counts the device buffers that echoframe_mex('init')
% allocates, and check_gpu_memory_fit compares them with the free VRAM. This checks
% the arithmetic against memory MEASURED on a GPU, and the dimensions that change it,
% with no MEX and no GPU, so it runs anywhere.
%
% The measurements are the memory held by the MATLAB process after init, read per
% process from `nvidia-smi --query-compute-apps` on an RTX 5070, with 256 IQ samples,
% 128 channels, a 256-by-256 grid and one PDI per ensemble. The buffers plus a CUDA
% context of 0.45 GiB must match them to within 64 MiB, which the function checked
% before it counted the raw and formatted RF and the PDI scratch could not do: it held
% about 55% of the real memory.
%
% Prereq: ECHOFRAME_PATH env var. No MEX, no GPU, no elevated privileges. Errors out
% (non-zero exit) on any FAIL.

ECHOFRAME_PATH = getenv('ECHOFRAME_PATH');
addpath(genpath(fullfile(ECHOFRAME_PATH)));
check_echoframe_path(ECHOFRAME_PATH);

pass = true;
MiB = 2^20;
contextBytes = 0.45 * 2^30;

%% Against the measured memory
%        angles  repeats  held (MiB)
measured = [ 1      16      436
             5     100      996
            10     100     1432
            15     150     2608
            20     200     4212
            30     200     5964
            30     250     7362];
for k = 1:size(measured, 1)
    [RS, RC, PD] = specs(measured(k, 1), measured(k, 2));
    bd = estimate_gpu_buffers(RS, RC, PD);
    estimate = sum(struct2array(bd)) + contextBytes;
    heldBytes = measured(k, 3) * MiB;
    pass = check(sprintf('%2d angles x %3d repeats: estimate %.2f GiB, held %.2f GiB', ...
                         measured(k, 1), measured(k, 2), estimate / 2^30, heldBytes / 2^30), ...
                 abs(estimate - heldBytes) < 64 * MiB) && pass;
end

%% The buffers the old estimate left out
[RS, RC, PD] = specs(30, 300);
bd = estimate_gpu_buffers(RS, RC, PD);
pass = check('the default holds the raw RF, 1.10 GiB', bd.rfRaw == 1179648000) && pass;
pass = check('the formatted RF is complex IQ, twice the raw size', bd.rfFormatted == 2 * bd.rfRaw) ...
       && pass;
pass = check('the padded and Fourier RF are the formatted size with all channels', ...
             bd.rfPadded == bd.rfFormatted && bd.rfFourier == bd.rfPadded) && pass;
pass = check('the PDI scratch is a complex and a float array of the ensemble', ...
             bd.pdiScratch == 256 * 256 * 300 * (8 + 4)) && pass;
pass = check('the covariance solve holds three complex N-by-N matrices', ...
             bd.covariance == 3 * 300^2 * 8) && pass;

%% Dimensions that change it
RS2 = RS;
RS2.nElements = 64;                      % half of the channels have an element
bd2 = estimate_gpu_buffers(RS2, RC, PD);
pass = check('fewer elements shrink only the formatted RF', ...
             bd2.rfFormatted == bd.rfFormatted / 2 && bd2.rfPadded == bd.rfPadded) && pass;

RS3 = rmfield(RS, {'nSamples', 'nElements'});
bd3 = estimate_gpu_buffers(RS3, RC, PD);
pass = check('a spec without nSamples or nElements gets the same answer', isequal(bd3, bd)) && pass;

PD2 = PD;
PD2.ensembleSize = 100;
PD2.shiftSize = 50;                      % 5 overlapping windows from 300 repeats
bd4 = estimate_gpu_buffers(RS, RC, PD2);
pass = check('overlapping PDI windows multiply the PDI output', bd4.pdi == 256 * 256 * 5 * 4) && pass;

%% The planner agrees with the estimate and no longer says a failing size fits
% check_gpu_memory_fit asks nvidia-smi for the VRAM, so it is not called here: this
% checks what it adds up, which is all of the breakdown and nothing else.
pass = check('the breakdown is only the buffers', ...
             isequal(sort(fieldnames(bd)'), sort({'rfRaw', 'rfFormatted', 'rfPadded', ...
             'rfFourier', 'bf', 'bmode', 'delayIndices', 'interpWeights', 'pdi', ...
             'pdiScratch', 'covariance'}))) && pass;
old = bd.rfPadded + bd.rfFourier + bd.bf + bd.delayIndices + bd.interpWeights + ...
      bd.pdi + 0.1 * bd.rfPadded;
pass = check('the old arithmetic missed more than a third of the buffers', ...
             old < 0.65 * sum(struct2array(bd))) && pass;

fprintf('\n==== %s ====\n', ternary(pass, 'ALL CHECKS PASSED', 'SOME CHECKS FAILED'));
if ~pass
    error('verify_gpu_memory_estimate:failures', 'The GPU memory estimate is wrong (see above).');
end

%% ---------------------------------------------------------------- local functions ----
function [RS, RC, PD] = specs(nTX, nRepeats)
% The effusive default: 256 IQ samples (512 stored), 128 channels, 256 x 256 grid.
RS = struct('nSamples', 512, 'nSamplesIQ', 256, 'nChannels', 128, 'nElements', 128, ...
            'nTransmissions', nTX, 'nRepeats', nRepeats);
RC = struct('nz', 256, 'nx', 256);
PD = struct('ensembleSize', nRepeats, 'shiftSize', nRepeats);
end

function ok = check(name, cond)
ok = logical(cond);
fprintf('  [%s] %s\n', ternary(ok, 'PASS', 'FAIL'), name);
end

function s = ternary(cond, a, b)
if cond; s = a; else; s = b; end
end
