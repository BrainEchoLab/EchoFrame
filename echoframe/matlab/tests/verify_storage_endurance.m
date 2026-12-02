% verify_storage_endurance - The storage endurance benchmark, end to end on a small sequence.
%
% storage_endurance runs echoframe_mex('process') on random RF of the exact size of a
% sequence, with its streams written to disk, and says whether the machine keeps up.
% This runs it on a few ensembles of a small sequence and checks what the run must
% hold whatever the drive does: the sizes, that the data does not compress away and its
% time tags valid, that the files really hold the ensembles, that the result is
% written and consistent, and that a buffer is updated in place (a copy of a 1 GiB
% ensemble per write would idle the drive and flatter it). The VERDICT depends on the
% drive and is only checked to be one of the four.
%
% Prereq: ECHOFRAME_PATH env var; echoframe_mex built (set MEX_DIR to pin a build);
%         a CUDA GPU. On Windows an elevated MATLAB, as for any storage test.
%
% Usage: run

clear; close all; clear mex;

ECHOFRAME_PATH = getenv('ECHOFRAME_PATH');
addpath(genpath(fullfile(ECHOFRAME_PATH)));
check_echoframe_path(ECHOFRAME_PATH);
if ~isempty(getenv('MEX_DIR'))
    addpath(getenv('MEX_DIR'));
end
fprintf('echoframe_mex: %s\n', which('echoframe_mex'));

pass = true;

%% A buffer is updated in place
% The loop writes fresh time tags into the pooled buffers. If MATLAB copied the
% buffer for that, each ensemble would cost a copy, and the pinned host address of
% EF_PIN_RF would change every time.
pool = {zeros(2^27, 4, 'int16')};            % 1 GiB
tags = ones(1000, 4, 'int16');
tCopy = timeit(@() copy_and_write(pool{1}, tags), 1);
tInPlace = tic;
for rep = 1:20
    pool{1}(1:1000, :) = tags;
end
tInPlace = toc(tInPlace) / 20;
pass = check(sprintf('writing tags into a pooled buffer does not copy it (%.1f ms against %.0f ms to copy)', ...
                     tInPlace * 1e3, tCopy * 1e3), tInPlace < 0.1 * tCopy) && pass;
clear pool

%% A small sequence
out_root = fullfile(tempdir, 'echoframe_verify_storage_endurance');
if isfolder(out_root); rmdir(out_root, 's'); end
mkdir(out_root);
resultFile = fullfile(out_root, 'result.json');

cfg = struct('nSamples', 512, 'nTransmissions', 5, 'nRepeats', 40, 'txrxPeriodUs', 67, ...
             'nBuffers', 4, 'maxBuffers', 12, 'enduranceGiB', 1, 'poolSize', 2, ...
             'reportEvery', 4, 'outputDir', out_root, 'keepFiles', true, ...
             'resultFile', resultFile, 'quiet', true);
result = storage_endurance(cfg);

nEvents = 5 * 40;
rfBytes = 512 * 128 * nEvents * 2;
pass = check('twelve ensembles were written', result.ensembles == 12) && pass;
pass = check('an ensemble of RF is nSamples x channels x events x 2 bytes', result.bytesPerEnsemble.rf == rfBytes) && pass;
pass = check('the time tags are one double per event', result.bytesPerEnsemble.timeTags == nEvents * 8) && pass;
pass = check('the period is events x the period between them', abs(result.sequence.periodS - nEvents * 67e-6) < 1e-12) && pass;
pass = check('the rate needed is what is written per period', ...
             abs(result.needMiBPerS * 2^20 - result.bytesPerEnsemble.written / result.sequence.periodS) < 1) && pass;
pass = check('the DMA is the RF over the link bandwidth', ...
             abs(result.dma.secondsPerEnsemble - rfBytes / (6 * 2^30)) < 1e-12) && pass;
pass = check('the DMA utilization is the RF rate over the link bandwidth', ...
             abs(result.dma.utilization - (rfBytes / result.sequence.periodS) / (6 * 2^30)) < 1e-9) && pass;

%% The data
% The default tissue model carries noise on every sample, so it is mostly but not fully
% incompressible; it must not collapse to the near-zero ratio a pattern or zeros would give.
pass = check(sprintf('the RF does not compress away (deflate leaves %.3f of it)', result.rfCompressionRatio), ...
             result.rfCompressionRatio > 0.5) && pass;
pass = check('every ensemble was checked and its time tags are valid', ...
             result.timeTags.checked == 12 && result.timeTags.corrupted == 0 && result.timeTags.delayed == 0) && pass;

%% The files hold what was written
rfFile = find_file(out_root, 'rf_acq.dat');
pass = check('an RF file was written', ~isempty(rfFile)) && pass;
if ~isempty(rfFile)
    info = dir(rfFile);
    pass = check(sprintf('it holds at least the twelve ensembles (%.0f MiB)', info.bytes / 2^20), ...
                 info.bytes >= 12 * rfBytes) && pass;
end

%% The result
pass = check('the verdict is one of the four', any(strcmp(result.verdict, ...
             {'sustainable', 'marginal', 'not_sustainable', 'does_not_fit'}))) && pass;
pass = check('the settled rate and the margin agree', ...
             abs(result.margin - result.settledMiBPerS / result.needMiBPerS) < 1e-9) && pass;
pass = check('the replay of the settled times is there', ...
             isfield(result.replay.settled, 'requiredBuffers') && result.replay.settled.requiredBuffers >= 2) && pass;
pass = check('there is a service time per ensemble', numel(result.serviceMs) == 12 && all(result.serviceMs > 0)) && pass;
pass = check('the intervals cover the run', result.intervals(end).ensemble == 12) && pass;

pass = check('the JSON result was written', isfile(resultFile)) && pass;
if isfile(resultFile)
    decoded = jsondecode(fileread(resultFile));
    pass = check('and says the same thing', strcmp(decoded.verdict, result.verdict) && ...
                 decoded.ensembles == result.ensembles) && pass;
end

%% Streams are chosen
rfOnly = storage_endurance(setfield(setfield(setfield(cfg, 'saveBF', false), 'savePDI', false), ...
                                    'saveRFTimeTag', false));  %#ok<SFLD>
pass = check('RF only writes only the RF', ...
             abs(rfOnly.bytesPerEnsemble.written - rfBytes) < 1 && ...
             isempty(fieldnames(rfOnly.producerStall)) == false && isfield(rfOnly.producerStall, 'rf') && ...
             ~isfield(rfOnly.producerStall, 'bf')) && pass;
pass = check('nothing saved is an error', throws(@() storage_endurance(setfield(setfield(setfield(setfield( ...
             cfg, 'saveRF', false), 'saveBF', false), 'savePDI', false), 'saveRFTimeTag', false)))) && pass; %#ok<SFLD>

fprintf('\n==== %s ====\n', ternary(pass, 'ALL CHECKS PASSED', 'SOME CHECKS FAILED'));
if pass
    rmdir(out_root, 's');
end
if ~pass
    error('verify_storage_endurance:failures', 'The endurance benchmark misbehaved (see above).');
end

%% ---------------------------------------------------------------- local functions ----
function first = copy_and_write(a, tags)
a(1:1000, :) = tags;                         % a is shared with the caller, so this copies
first = a(1);
end

function f = find_file(root, name)
d = dir(fullfile(root, '**', name));
if isempty(d), f = ''; else, f = fullfile(d(1).folder, d(1).name); end
end

function ok = throws(fcn)
ok = false;
try
    fcn();
catch
    ok = true;
end
end

function ok = check(name, cond)
ok = logical(cond);
fprintf('  [%s] %s\n', ternary(ok, 'PASS', 'FAIL'), name);
end

function s = ternary(cond, a, b)
if cond; s = a; else; s = b; end
end
