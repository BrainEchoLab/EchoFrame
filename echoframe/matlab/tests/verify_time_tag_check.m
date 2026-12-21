% verify_time_tag_check - The RF time-tag integrity check, end to end through the MEX.
%
% Verasonics hardware writes a 32-bit tick counter into the first two samples of every
% channel of every TX/RX event. When ReceiveSpec describes them, echoframe_mex checks
% them on every process() call and reports on the ensemble:
%
%   ReceiveSpec.hasTimeTags            logical, the RF carries tags (default false)
%   ReceiveSpec.transmitReceiveTimeMus event period in us, the expected step
%   ReceiveSpec.timeTagTickMus         tick length in us (default 25)
%   report = echoframe_mex('time_tag_report')   result of the last process() call
%
% This plants synthetic tags in a simulated RF buffer and checks the verdicts:
%
%   healthy, a stall of the sequencer and where it happened, time stepping
%   backwards, a late ensemble, and the patterns a DMA race could leave (the end of
%   memory is a later ensemble, whole channels from the previous frame, a block
%   inside the time series of some channels, a single bad tag).
%
% The check runs on the GPU, on every event of every channel. The verdicts are
% checked without MATLAB by efcore/tests/time_tag_check_test.cpp and the kernel by
% efcore/tests/time_tag_check_gpu_test.cu; this proves the MEX plumbing around them.
%
% No elevation needed -- every storage save flag is false, so no Handler is built.
%
% Prereq: ECHOFRAME_PATH env var; echoframe_mex built (set MEX_DIR to pin a build).
%         GPU required -- the MEX really initialises EchoFrame.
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

%% Specs -- storage structs are built but every save flag is false
ProbeSpec.pitch          = 300e-6;
ProbeSpec.Fc             = 5e6;
ProbeSpec.nElements      = 128;

TransmitSpec.c0          = 1540;
TransmitSpec.type        = 'planewave';
TransmitSpec.steer       = [-10 0 10];
TransmitSpec.apodization = ones(ProbeSpec.nElements, 1);

ReceiveSpec.nRepeats       = 40;
ReceiveSpec.Fs             = 20e6;
ReceiveSpec.nTransmissions = numel(TransmitSpec.steer);
ReceiveSpec.samplingMode   = 'BS100BW';
ReceiveSpec.nBuffers       = 1;
ReceiveSpec.transmitReceiveTimeMus = 67;

ReconSpec.bfDataType        = 'complex single';
ReconSpec.filterFrequencies = logical(false);
ReconSpec.getBF             = logical(true);
ReconSpec.getPDI            = logical(true);
ReconSpec.extraVoxelsZ      = 0;
ReconSpec.extraVoxelsX      = 128;
ReconSpec.c0                = TransmitSpec.c0;
ReconSpec.cropBF            = logical(false);
ReconSpec.croppingROI       = int32([0;1;0;1]);

PDISpec.ensembleSize = ReceiveSpec.nRepeats;
PDISpec.threshold    = single(0.4);
PDISpec.shiftSize    = ReceiveSpec.nRepeats;
PDISpec.cropPDI      = logical(false);
PDISpec.svdMethod    = 'Covariance';

[RF, ProbeSpec, TransmitSpec, ReceiveSpec] = ...
    simulate_logo_rf(ProbeSpec, TransmitSpec, ReceiveSpec); %#ok<ASGLU>
ReceiveSpec.nSamplesIQ = ReceiveSpec.nSamples / 2;
[ProbeSpec, ReceiveSpec, ReconSpec] = ...
    initialize_image_reconstruction(ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec);

out_root = fullfile(tempdir, 'echoframe_verify_time_tag_check');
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
[ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec, PDISpec] = ...
    echoframe_validate_structs(ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec, PDISpec); %#ok<ASGLU>

nSamples  = double(ReceiveSpec.nSamples);
nEvents   = double(ReceiveSpec.nTransmissions) * double(ReceiveSpec.nRepeats);
nChannels = size(RF, 2);
assert(size(RF, 1) == nSamples * nEvents, 'RF rows are not nSamples * nEvents.');

eventPeriodSeconds = double(ReceiveSpec.transmitReceiveTimeMus) * 1e-6;
tickSeconds        = 1 / 4e4;
periodTicks        = eventPeriodSeconds / tickSeconds;
ensembleTicks      = round(nEvents * periodTicks);   % between the starts of two ensembles
startTick          = uint32(1000000);

initArgs = {ReconSpec, PDISpec, BFStorageSpec, PDIStorageSpec, RFTimeTagStorageSpec, RFStorageSpec};
pass = true;

%% Settings are validated, naming the field
bad = ReceiveSpec;
bad.hasTimeTags = 1;                         % numeric, not logical
pass = check('hasTimeTags that is not logical is rejected, naming the field', ...
             errors_naming(@() echoframe_mex('init', bad, initArgs{:}), 'hasTimeTags')) && pass;
bad = ReceiveSpec;
bad.hasTimeTags = true;
bad.timeTagTickMus = -1;
pass = check('a negative timeTagTickMus is rejected, naming the field', ...
             errors_naming(@() echoframe_mex('init', bad, initArgs{:}), 'timeTagTickMus')) && pass;
bad = ReceiveSpec;
bad.hasTimeTags = true;
bad.transmitReceiveTimeMus = -5;
pass = check('a negative transmitReceiveTimeMus is rejected, naming the field', ...
             errors_naming(@() echoframe_mex('init', bad, initArgs{:}), 'transmitReceiveTimeMus')) && pass;

%% Without hasTimeTags nothing is checked
echoframe_mex('init', ReceiveSpec, initArgs{:});
echoframe_mex('process', plant_tags(RF, nSamples, healthy_ticks(startTick, nEvents, nChannels, periodTicks)), false);
report = echoframe_mex('time_tag_report');
pass = check('no hasTimeTags: nothing is checked', ~report.checked) && pass;
echoframe_mex('destroy');

%% With hasTimeTags: a healthy ensemble, then the next one on time
ReceiveSpec.hasTimeTags = true;
echoframe_mex('init', ReceiveSpec, initArgs{:});
cleanup = onCleanup(@() echoframe_mex('destroy')); %#ok<NASGU>

% Ensembles advance in time: `cursor` is where the next one starts, one event period
% after the last tag of the previous one, and each ensemble moves it on.
cursor = startTick;
report = process_with(RF, nSamples, healthy_ticks(cursor, nEvents, nChannels, periodTicks));
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('healthy: checked, not corrupted, not delayed', ...
             report.checked && ~report.corrupted && ~report.delayed) && pass;
pass = check('healthy: every event was checked', report.nEventsChecked == nEvents) && pass;
pass = check('healthy: the steps are two or three ticks', report.minStepTicks == 2 && report.maxStepTicks == 3) && pass;
pass = check('healthy: no channel disagrees', report.nChannelDisagreements == 0) && pass;
pass = check('healthy: the first ensemble has no predecessor', ~report.hasPreviousEnsemble) && pass;
pass = check('healthy: first tag is the planted one', ...
             abs(report.firstTagSeconds - double(startTick) * tickSeconds) < 1e-9) && pass;
pass = check('the check takes well under the ensemble period', ...
             report.elapsedMs > 0 && report.elapsedMs < 50) && pass;

report = process_with(RF, nSamples, healthy_ticks(cursor, nEvents, nChannels, periodTicks));
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('next ensemble on time: relates to its predecessor', report.hasPreviousEnsemble) && pass;
pass = check('next ensemble on time: not delayed, not corrupted', ~report.delayed && ~report.corrupted) && pass;

%% A stall of the sequencer lengthens every channel by the same amount
T = healthy_ticks(cursor, nEvents, nChannels, periodTicks);
T(round(nEvents / 2):end, :) = T(round(nEvents / 2):end, :) + uint32(4000);
report = process_with(RF, nSamples, T);
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('stall: delayed, not corrupted', report.delayed && ~report.corrupted) && pass;
pass = check('stall: the span error is the stall', ...
             abs(report.spanErrorSeconds - 4000 * tickSeconds) < 5 * tickSeconds) && pass;
stallEvent = round(nEvents / 2) - 2;   % zero-based event before the step: events from round(nEvents/2) shifted
pass = check('stall: the long step is found where it happened', report.maxStepEvent == stallEvent) && pass;
pass = check('stall: the long step is the stall', ...
             abs(report.maxStepErrorSeconds - 4000 * tickSeconds) < 5 * tickSeconds) && pass;

%% An ensemble that starts late
% Judged against a trusted predecessor: a corrupted ensemble is not one.
report = process_with(RF, nSamples, healthy_ticks(cursor + uint32(5000), nEvents, nChannels, periodTicks));
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('late start: delayed, not corrupted', report.delayed && ~report.corrupted) && pass;
pass = check('late start: the gap error is the delay', ...
             abs(report.gapErrorSeconds - 5000 * tickSeconds) < 5 * tickSeconds) && pass;

%% Time steps backwards while every channel agrees
T = healthy_ticks(cursor, nEvents, nChannels, periodTicks);
T(round(nEvents / 2):end, :) = T(round(nEvents / 2):end, :) - uint32(1000);
report = process_with(RF, nSamples, T);
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('backwards step: corrupted, not delayed', report.corrupted && ~report.delayed) && pass;
pass = check('backwards step: found where it happened', report.minStepEvent == stallEvent) && pass;
pass = check('backwards step: the step is negative', report.minStepTicks < 0) && pass;

%% DMA race: the end of memory is a later ensemble
T = healthy_ticks(cursor, nEvents, nChannels, periodTicks);
c = round(nChannels / 2);
T(round(nEvents / 3):end, c) = T(round(nEvents / 3):end, c) + uint32(2 * ensembleTicks);
T(:, c + 1:end) = T(:, c + 1:end) + uint32(2 * ensembleTicks);
report = process_with(RF, nSamples, T);
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('end of memory is a later ensemble: corrupted', report.corrupted) && pass;
pass = check('end of memory is a later ensemble: channels disagree', report.nChannelDisagreements > 0) && pass;

%% DMA race: blocks of whole channels from the previous frame
T = healthy_ticks(cursor, nEvents, nChannels, periodTicks);
T(:, 41:48) = T(:, 41:48) + uint32(ensembleTicks);
report = process_with(RF, nSamples, T);
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('whole-channel block: corrupted', report.corrupted) && pass;
pass = check('whole-channel block: the first event already disagrees', report.firstDisagreeingEvent == 0) && pass;

%% A block inside the time series of some channels
T = healthy_ticks(cursor, nEvents, nChannels, periodTicks);
T(20:80, 41:48) = T(20:80, 41:48) + uint32(ensembleTicks);
report = process_with(RF, nSamples, T);
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('block inside the channels: corrupted', report.corrupted) && pass;
pass = check('block inside the channels: the first bad event is the first of the block', ...
             report.firstDisagreeingEvent == 19) && pass;
pass = check('block inside the channels: every event of the block disagrees', ...
             report.nChannelDisagreements == 61) && pass;

%% A single bad tag
T = healthy_ticks(cursor, nEvents, nChannels, periodTicks);
T(77, 5) = T(77, 5) + uint32(9);
report = process_with(RF, nSamples, T);
cursor = next_start(report, tickSeconds, periodTicks);
pass = check('a single tag: corrupted', report.corrupted) && pass;
pass = check('a single tag: found at that event', report.firstDisagreeingEvent == 76) && pass;
pass = check('a single tag: the spread is the difference', report.maxChannelSpreadTicks == 9) && pass;

%% A new recording does not relate to the last ensemble of the previous one
% Each starts at startTick, before the healthy ensemble processed last has ended.
process_with(RF, nSamples, healthy_ticks(cursor, nEvents, nChannels, periodTicks));
for command = {'re-init experiment', 're-init storage'}
    echoframe_mex(command{1}, BFStorageSpec, PDIStorageSpec, RFTimeTagStorageSpec);
    report = process_with(RF, nSamples, healthy_ticks(startTick, nEvents, nChannels, periodTicks));
    pass = check([command{1} ': the first ensemble has no predecessor'], ...
                 report.checked && ~report.hasPreviousEnsemble && ~report.corrupted && ~report.delayed) && pass;
end

%% A different tick length
% The same event period is half as many ticks, and the span in seconds follows.
echoframe_mex('destroy');
ReceiveSpec.timeTagTickMus = 2 * tickSeconds * 1e6;
echoframe_mex('init', ReceiveSpec, initArgs{:});
report = process_with(RF, nSamples, healthy_ticks(startTick, nEvents, nChannels, periodTicks / 2));
pass = check('a doubled tick with half the ticks per event is healthy', ...
             report.checked && ~report.corrupted && ~report.delayed) && pass;
pass = check('a doubled tick: the span is the time the events take', ...
             abs(report.spanSeconds - (nEvents - 1) * eventPeriodSeconds) < 0.02 * report.spanSeconds) && pass;

%% An init without the optional fields uses the defaults, not the previous init's values
echoframe_mex('destroy');
echoframe_mex('init', rmfield(ReceiveSpec, {'timeTagTickMus', 'transmitReceiveTimeMus'}), initArgs{:});
report = process_with(RF, nSamples, healthy_ticks(startTick, nEvents, nChannels, 3 * periodTicks));
pass = check('no tick given: the span uses the default tick', ...
             abs(report.spanSeconds - 3 * (nEvents - 1) * eventPeriodSeconds) < 0.02 * report.spanSeconds) && pass;
pass = check('no period given: a slow sequence is not judged', ...
             report.checked && ~report.corrupted && ~report.delayed) && pass;

fprintf('\n==== %s ====\n', ternary(pass, 'ALL CHECKS PASSED', 'SOME CHECKS FAILED'));
echoframe_cleanup_dir(out_root);
if ~pass
    error('verify_time_tag_check:failures', 'The time-tag check gave a wrong verdict (see above).');
end

%% ---------------------------------------------------------------- local functions ----
function T = healthy_ticks(startTick, nEvents, nChannels, periodTicks)
% [nEvents, nChannels] uint32 tags: every channel carries the same tag for an event.
col = startTick + uint32(floor((0:nEvents-1)' * periodTicks));
T = repmat(col, 1, nChannels);
end

function tick = next_start(report, tickSeconds, periodTicks)
% Where an ensemble that follows on time starts: one event period after the last tag.
tick = uint32(round(report.lastTagSeconds / tickSeconds + periodTicks));
end

function RF = plant_tags(RF, nSamples, T)
% Write the tags into the first two samples of every channel of every event.
nEvents = size(T, 1);
rows = (0:nEvents-1)' * nSamples + 1;
lo = uint16(bitand(T, uint32(65535)));
hi = uint16(bitshift(T, -16));
RF(rows, :)     = reshape(typecast(lo(:), 'int16'), size(lo));
RF(rows + 1, :) = reshape(typecast(hi(:), 'int16'), size(hi));
end

function report = process_with(RF, nSamples, T)
echoframe_mex('process', plant_tags(RF, nSamples, T), false);
report = echoframe_mex('time_tag_report');
end

function ok = errors_naming(fcn, text)
ok = false;
try
    fcn();
catch ME
    ok = contains(ME.message, text);
end
end

function ok = check(name, cond)
ok = logical(cond);
fprintf('  [%s] %s\n', ternary(ok, 'PASS', 'FAIL'), name);
end

function s = ternary(cond, a, b)
if cond; s = a; else; s = b; end
end
