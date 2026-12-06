% verify_recon_table_sizes - Fourier lookup tables that do not match the sequence must be rejected.
%
% The core copies each ReconSpec lookup table by the size the sequence implies and uses
% every delayIndices value as an unclamped fast-time index, so a stale table is read out
% of bounds. The MEX must reject, with an error naming the field:
%
%   - tables built for one transmission fewer      (element count)
%   - a delay index of nSamplesIQ, and one of -1   (value range)
%   - a permuted delayIndices with the right count (dimensions)
%
% and must still:
%
%   - accept the same stale tables in init_pdi_only, which never reads them
%   - leave a running session unchanged when 're-init storage' is rejected: a later
%     'process' returns frames of the original size.
%
% Each rejection follows a control init that succeeds, so a failure is attributable.
%
% Prereq: ECHOFRAME_PATH env var; echoframe_mex built (set MEX_DIR to pin a build).
%         GPU required. No elevation needed -- every storage save flag is false.
%         No toolboxes: the specs are built by hand.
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

%% Base specs, built by hand
% Only the shape and range of the tables matter here, so they are filled with
% small deterministic data instead of initialize_image_reconstruction, which
% needs the Signal Processing Toolbox.
rng(0);
nEl = 128; nTX = 3; nIQ = 128;

ProbeSpec.pitch           = 300e-6;
ProbeSpec.Fc              = 5e6;
ProbeSpec.nElements       = nEl;
ProbeSpec.elementPosition = [(1:nEl)' * ProbeSpec.pitch, zeros(nEl, 4)];

TransmitSpec.c0             = 1540;
TransmitSpec.type           = 'planewave';
TransmitSpec.steer          = [-10 0 10];
TransmitSpec.apodization    = ones(nEl, 1);
TransmitSpec.transmitDelays = zeros(nEl, 1, nTX);

ReceiveSpec.nRepeats             = 40;
ReceiveSpec.Fs                   = 20e6;
ReceiveSpec.nTransmissions       = nTX;
ReceiveSpec.samplingMode         = 'BS100BW';
ReceiveSpec.samplesPerWavelength = 2;
ReceiveSpec.nBuffers             = 1;
ReceiveSpec.nSamples             = 2 * nIQ;
ReceiveSpec.nSamplesIQ           = nIQ;
ReceiveSpec.nChannels            = nEl;
ReceiveSpec.channel2ElementMap   = (0:nEl-1)';
ReceiveSpec.startDepthMm         = 0;
ReceiveSpec.actualEndDepthMm     = 20;

nz = nIQ; nx = nEl + 128;
ReconSpec.bfDataType           = 'complex single';
ReconSpec.filterFrequencies    = logical(false);
ReconSpec.getBF                = logical(true);
ReconSpec.getPDI               = logical(true);
ReconSpec.extraVoxelsZ         = 0;
ReconSpec.extraVoxelsX         = 128;
ReconSpec.c0                   = TransmitSpec.c0;
ReconSpec.cropBF               = logical(false);
ReconSpec.croppingROI          = int32([0;1;0;1]);
ReconSpec.nz                   = int32(nz);
ReconSpec.nx                   = int32(nx);
ReconSpec.tgcVector            = ones(1, nIQ);
ReconSpec.delayIndices         = int32(randi([0 nIQ-1], nIQ, nEl, nTX));
ReconSpec.interpolationWeights = complex(single(1e-3 * randn(nIQ, nEl, nTX)), ...
                                         single(1e-3 * randn(nIQ, nEl, nTX)));
ReconSpec.frequencyAxis        = single(linspace(-1, 1, nIQ) * 5e6);
ReconSpec.planewaveDelays      = single(1e-3 * randn(nTX, 2));
ReconSpec.xAxis                = linspace(-nEl/2, nEl/2, nx) * ProbeSpec.pitch * 1e3;
ReconSpec.zAxis                = linspace(0, 20, nz);
ReconSpec.imageSize            = [nz nx];

PDISpec.ensembleSize = ReceiveSpec.nRepeats;
PDISpec.threshold    = single(0.4);
PDISpec.shiftSize    = ReceiveSpec.nRepeats;
PDISpec.cropPDI      = logical(false);
PDISpec.svdMethod    = 'Covariance';

RF = int16(100 * randn(ReceiveSpec.nSamples * nTX * ReceiveSpec.nRepeats, nEl));

out_root = fullfile(tempdir, 'echoframe_verify_recon_tables');
if isfolder(out_root); rmdir(out_root, 's'); end
mkdir(out_root);

StorageSpec.folderStoragePath   = out_root;
StorageSpec.saveRF              = logical(false);
StorageSpec.saveBF              = logical(false);
StorageSpec.savePDI             = logical(false);
StorageSpec.saveRFTimeTag       = logical(false);
StorageSpec.preallocateFullFile = logical(false);
ExperimentSpec.numberOfPDIsExperiment = 1;

[BFStorageSpec, PDIStorageSpec, RFTimeTagStorageSpec, RFStorageSpec] = ...
    init_storage('init', StorageSpec, ReceiveSpec, ReconSpec, PDISpec, ExperimentSpec, TransmitSpec, ProbeSpec);
[~, ~, ReceiveSpec, ReconSpec, PDISpec] = ...
    echoframe_validate_structs(ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec, PDISpec);


% Tables as they would be left from a sequence with one transmission fewer.
stale = ReconSpec;
stale.delayIndices         = ReconSpec.delayIndices(:, :, 1:end-1);
stale.interpolationWeights = ReconSpec.interpolationWeights(:, :, 1:end-1);
stale.planewaveDelays      = ReconSpec.planewaveDelays(1:end-1, :);

tooHigh = ReconSpec;
tooHigh.delayIndices(end) = int32(nIQ);
negative = ReconSpec;
negative.delayIndices(1) = int32(-1);
permuted = ReconSpec;
permuted.delayIndices = permute(ReconSpec.delayIndices, [3 2 1]);

pass = true;

%% Control: the unmodified tables initialise
[ok, msg] = try_init('init', ReceiveSpec, ReconSpec, PDISpec);
pass = check(sprintf('control: matching tables initialise (%s)', error_detail(msg)), ok) && pass;

%% Rejections
cases = {
    stale,    'planewaveDelays', 'tables for one transmission fewer'
    tooHigh,  'delayIndices',    'delay index of nSamplesIQ'
    negative, 'delayIndices',    'delay index of -1'
    permuted, 'delayIndices',    'permuted delayIndices, same count'
};
for i = 1:size(cases, 1)
    [ok, msg] = try_init('init', ReceiveSpec, cases{i, 1}, PDISpec);
    % The error must name the field, or an unrelated validation firing first
    % would still look green.
    named = ~ok && contains(msg, cases{i, 2});
    pass = check(sprintf('%-34s rejected (%s)', cases{i, 3}, error_detail(msg)), named) && pass;
end

%% PDI-only never reads the tables, so stale ones are accepted
[ok, msg] = try_init('init_pdi_only', ReceiveSpec, stale, PDISpec);
pass = check(sprintf('init_pdi_only accepts stale tables (%s)', error_detail(msg)), ok) && pass;

%% A rejected re-init leaves the running session unchanged
echoframe_mex('init', ReceiveSpec, ReconSpec, PDISpec);
[~, bmodeBefore] = echoframe_mex('process', RF, false);

reinitRecon = stale;
reinitRecon.nz = int32(ReconSpec.nz / 2);
cropBF = BFStorageSpec;
cropBF.crop = logical(true);
rejected = false;
msg = '';
try
    echoframe_mex('re-init storage', cropBF, PDIStorageSpec, RFTimeTagStorageSpec, ...
                  RFStorageSpec, reinitRecon, PDISpec);
catch ME
    rejected = true;
    msg = ME.message;
end
pass = check(sprintf('re-init with stale tables rejected (%s)', error_detail(msg)), ...
             rejected && contains(msg, 'planewaveDelays')) && pass;

[~, bmodeAfter] = echoframe_mex('process', RF, false);
pass = check(sprintf('session keeps its frame size after the rejected re-init (%s -> %s)', ...
                     mat2str(size(bmodeBefore)), mat2str(size(bmodeAfter))), ...
             isequal(size(bmodeBefore), size(bmodeAfter))) && pass;
echoframe_mex('destroy');
clear mex;

fprintf('\n==== %s ====\n', ternary(pass, 'ALL CHECKS PASSED', 'SOME CHECKS FAILED'));
if ~pass
    error('verify_recon_table_sizes:failures', ...
          'A mismatched lookup table was accepted, or a valid one rejected (see above).');
end

echoframe_cleanup_dir(out_root);

%% ---------------------------------------------------------------- local functions ----
function [ok, msg] = try_init(command, receive, recon, pdi)
ok = true;
msg = '';
try
    echoframe_mex(command, receive, recon, pdi);
catch ME
    ok = false;
    msg = ME.message;
end
if ok
    echoframe_mex('destroy');
end
clear mex;
end

function t = error_detail(msg)
% A C++ exception reaches MATLAB as MATLAB:unexpectedCPPexception, where the
% first line is boilerplate and the useful part is the What() line.
if isempty(msg)
    t = 'no error raised';
    return;
end
parts = strsplit(strtrim(msg), newline);
t = strtrim(parts{1});
for i = 1:numel(parts)
    if contains(parts{i}, 'What() is:')
        t = strtrim(extractAfter(parts{i}, 'What() is:'));
        break;
    end
end
t = strtrim(erase(t, '..'));
if numel(t) > 64
    t = [t(1:61) '...'];
end
end

function ok = check(name, cond)
ok = logical(cond);
fprintf('  [%s] %s\n', ternary(ok, 'PASS', 'FAIL'), name);
end

function s = ternary(cond, a, b)
if cond; s = a; else; s = b; end
end
