function result = storage_endurance(cfg)
%STORAGE_ENDURANCE  Can this machine run this sequence, with storage on, for as long as a recording lasts?
%
%  RESULT = STORAGE_ENDURANCE(CFG) runs echoframe_mex('process') back to back on
%  random RF of the exact size of the sequence in CFG, with the streams in CFG saved
%  to disk, and reports whether the whole pipeline -- GPU transfer, beamforming,
%  PDI and the writes -- keeps up with the sequence's period, and for how long.
%  CFG is a struct, or the path of a JSON file holding one.
%
%  WHY IT IS LONG. An SSD absorbs writes into a fast cache and reports its burst
%  rate for as long as the cache lasts, tens to hundreds of GiB on a big drive. A
%  short run measures the cache. The run writes ENDURANCEGIB, clamped to half the
%  free space, and the settled rate is that of the last SETTLETAIL of it.
%
%  WHAT THE DATA IS. Of the exact size of the sequence, in a small pool of distinct
%  buffers that is cycled (generating a fresh buffer between writes would leave the
%  drive idle for seconds and flatter it). The first two samples of every event hold
%  valid, continuous time tags, so the time-tag check and its storage run as they do
%  in acquisition. Two models, cfg.dataModel:
%
%    'tissue' (default)  a static scatterer pattern, modulated slowly, plus noise: a
%                        low-rank ensemble with one dominant component, as real fUSI
%                        RF is.
%    'random'            uniform int16, full entropy, nothing for a drive to compress.
%                        Conservative for a compressing filesystem. Beamforming and PDI
%                        take the same time as for tissue-like data.
%
%  The data does not change the GPU time measurably; all-zero data does, because
%  untouched zero pages make the host-to-device copy look faster, and compresses.
%  The compression the drive could find is reported in result.rfCompressionRatio.
%
%  WHAT IT CANNOT SEE. The hardware DMAs the RF into the host while this runs, which
%  competes for memory bandwidth, and it is not reproduced. The DMA is modelled as a
%  delay on when a frame can be used (see RING_REPLAY), not as processing time.
%
%  Required fields of CFG:
%    nSamples          stored RF samples per channel per TX/RX event
%    nTransmissions    plane-wave angles per ensemble
%    nRepeats          ensemble size
%    txrxPeriodUs      time between TX/RX events [us], an integer
%
%  Optional fields (default):
%    nChannels (128), samplingMode ('BS100BW'), soundSpeed (1510),
%    extraVoxelsX (128), extraVoxelsZ (0),
%    saveRF, saveBF, savePDI, saveRFTimeTag (all true),
%    nBuffers (4)          receive ring depth, also the RF write queue depth,
%    dmaGiBPerS (6)        DMA bandwidth of the Verasonics link [GiB/s],
%    preallocate (false), pinRF (true), slotRings (true)   as in effusive (slotRings can
%                          also be [BF PDI timetag]),
%    enduranceGiB (400), maxBuffers (Inf), poolSize (3), settleTail (0.33),
%    dataModel ('tissue'), rfAmplitude (2000)  the scatterer amplitude, or for 'random'
%                          the RF is uniform in [-A, A-1] (use 32768 for full entropy),
%                          noiseStd (40)       of the 'tissue' model,
%    hasTimeTags (true)    plant tags and let the MEX check them,
%    reportEvery (8), outputDir (under echoframe_data_root), keepFiles (false),
%    resultFile ('')       write the result there as JSON, quiet (false).
%
%  Needs a CUDA GPU and echoframe_mex, and on Windows an elevated MATLAB, as any
%  script that writes a recording does.
%
%  RESULT.verdict is one of
%    'sustainable'      the drive settles at 1.25x the rate needed or more, and the
%                       replay of the settled times never overruns the ring,
%    'marginal'         it keeps up with less than 25% to spare, or the ring is full,
%    'not_sustainable'  it settles below the rate needed, or the replay overruns,
%    'does_not_fit'     it was behind from the first interval.
%
%  The 25% is a judgement, not a measurement.
%
%  See also RING_REPLAY, BENCHMARK_STORAGE, CHECK_GPU_MEMORY_FIT.

if ischar(cfg) || isstring(cfg)
    cfg = jsondecode(fileread(char(cfg)));
end
cfg = with_defaults(cfg);

C = 1024^2;                      % bytes per MiB
G = 1024^3;                      % bytes per GiB
emit = @(varargin) say_if(cfg.quiet, varargin{:});

%% Specs: the sequence, built as acquisition builds it
% simulate_logo_rf fills the runtime fields of the specs (channel map, Fs, ...), and
% it is slow in proportion to the ensemble, so it runs on a tiny one. Then the
% counts that set the sizes are overridden.
ProbeSpec.pitch          = 300e-6;
ProbeSpec.Fc             = 5e6;
ProbeSpec.nElements      = cfg.nChannels;

TransmitSpec.c0          = cfg.soundSpeed;
TransmitSpec.type        = 'planewave';
TransmitSpec.steer       = 0;
TransmitSpec.apodization = ones(ProbeSpec.nElements, 1);

ReceiveSpec.nRepeats       = 2;
ReceiveSpec.Fs             = 20e6;
ReceiveSpec.nTransmissions = 1;
ReceiveSpec.samplingMode   = cfg.samplingMode;
ReceiveSpec.nBuffers       = 1;

[~, ProbeSpec, TransmitSpec, ReceiveSpec] = simulate_logo_rf(ProbeSpec, TransmitSpec, ReceiveSpec);

nTX = cfg.nTransmissions;
nRepeats = cfg.nRepeats;
ReceiveSpec.nSamples       = cfg.nSamples;
ReceiveSpec.nSamplesIQ     = cfg.nSamples / 2;
ReceiveSpec.nRepeats       = nRepeats;
ReceiveSpec.nTransmissions = nTX;
ReceiveSpec.nBuffers       = cfg.nBuffers;
TransmitSpec.steer         = ternary(nTX == 1, 0, linspace(-10, 10, nTX));
% simulate_logo_rf built the transmit delays for its own three angles; the lookup tables
% are sized from them, so they must describe this sequence or the GPU reads past them.
TransmitSpec.transmitDelays = zeros(ProbeSpec.nElements, 1, nTX);
for i = 1:nTX
    TransmitSpec.transmitDelays(:, 1, i) = ProbeSpec.elementPosition(:, 1) * tand(TransmitSpec.steer(i)) / TransmitSpec.c0;
end
% The hardware time tags are on, as on a real system, and the period is what the
% check expects between events.
ReceiveSpec.hasTimeTags            = logical(cfg.hasTimeTags);
ReceiveSpec.transmitReceiveTimeMus = double(cfg.txrxPeriodUs);

ReconSpec.bfDataType        = 'complex single';
ReconSpec.filterFrequencies = logical(false);
ReconSpec.getBF             = logical(true);
ReconSpec.getPDI            = logical(true);
ReconSpec.extraVoxelsZ      = cfg.extraVoxelsZ;
ReconSpec.extraVoxelsX      = cfg.extraVoxelsX;
ReconSpec.c0                = TransmitSpec.c0;
ReconSpec.cropBF            = logical(false);
ReconSpec.croppingROI       = int32([0; 1; 0; 1]);

PDISpec.ensembleSize = nRepeats;
PDISpec.threshold    = single(0.4);
PDISpec.shiftSize    = nRepeats;
PDISpec.cropPDI      = logical(false);
PDISpec.svdMethod    = 'Covariance';

[ProbeSpec, ReceiveSpec, ReconSpec] = ...
    initialize_image_reconstruction(ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec);

%% What one ensemble costs
nEvents = nTX * nRepeats;
nEns    = max(0, floor((nRepeats - PDISpec.ensembleSize) / PDISpec.shiftSize) + 1);
bytes.rf       = cfg.nSamples * cfg.nChannels * nEvents * 2;
bytes.bf       = double(ReconSpec.nz) * double(ReconSpec.nx) * nRepeats * 8;
bytes.pdi      = double(ReconSpec.nz) * double(ReconSpec.nx) * nEns * 4;
bytes.timeTags = nEvents * 8;
saved = [cfg.saveRF, cfg.saveBF, cfg.savePDI, cfg.saveRFTimeTag];
perStream = [bytes.rf, bytes.bf, bytes.pdi, bytes.timeTags];
bytes.written = sum(saved .* perStream);
if bytes.written == 0
    error('storage_endurance:nothingSaved', 'No stream is saved, so there is nothing to measure.');
end
periodS = nEvents * cfg.txrxPeriodUs * 1e-6;
needBytesS = bytes.written / periodS;
dmaBytesS  = cfg.dmaGiBPerS * G;
dmaS       = bytes.rf / dmaBytesS;
dmaUtil    = (bytes.rf / periodS) / dmaBytesS;

%% How much to write
if isempty(cfg.outputDir)
    cfg.outputDir = fullfile(echoframe_data_root(), 'echoframe_endurance');
end
cfgOut = fullfile(cfg.outputDir, 'endurance');
if ~exist(cfgOut, 'dir'), mkdir(cfgOut); end
freeBytes = query_free_bytes(cfgOut);
nBuf = min(floor(min(cfg.enduranceGiB * G, freeBytes / 2) / bytes.written), cfg.maxBuffers);
if nBuf < 4
    error('storage_endurance:noRoom', ...
          ['An ensemble writes %.0f MiB and only %.1f GiB is free at %s, so an ' ...
           'endurance run cannot get past its own warmup. Free space, or test a ' ...
           'configuration that writes less.'], bytes.written / C, freeBytes / G, cfgOut);
end

emit('\n==== endurance: can this machine run this sequence? ====\n');
emit('  sequence    %d angles x %d repeats, %d samples, %d us between events\n', ...
    nTX, nRepeats, cfg.nSamples, cfg.txrxPeriodUs);
emit('  per ensemble  RF %.0f MiB, BF %.0f MiB, PDI %.2f MiB, time tags %.0f KiB\n', ...
    bytes.rf / C, bytes.bf / C, bytes.pdi / C, bytes.timeTags / 1024);
emit('  saved       %s = %.0f MiB per ensemble\n', stream_names(saved), bytes.written / C);
emit('  period      %.0f ms  ->  needs %.0f MiB/s sustained\n', periodS * 1e3, needBytesS / C);
emit('  DMA         %.0f ms per ensemble, %.0f%% of %.1f GiB/s\n', dmaS * 1e3, 100 * dmaUtil, cfg.dmaGiBPerS);
emit('  writing     %d ensembles = %.1f GiB to %s\n', nBuf, nBuf * bytes.written / G, cfgOut);

%% Storage, then the MEX, as acquisition does
StorageSpec.folderStoragePath   = cfgOut;
StorageSpec.saveRF              = logical(cfg.saveRF);
StorageSpec.saveBF              = logical(cfg.saveBF);
StorageSpec.savePDI             = logical(cfg.savePDI);
StorageSpec.saveRFTimeTag       = logical(cfg.saveRFTimeTag);
StorageSpec.preallocateFullFile = logical(cfg.preallocate);
ExperimentSpec.numberOfPDIsExperiment = nBuf;

[BFStorageSpec, PDIStorageSpec, RFTimeTagStorageSpec, RFStorageSpec] = ...
    init_storage('init', StorageSpec, ReceiveSpec, ReconSpec, PDISpec, ...
                 ExperimentSpec, TransmitSpec, ProbeSpec);
[ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec, PDISpec] = ...
    echoframe_validate_structs(ProbeSpec, TransmitSpec, ReceiveSpec, ReconSpec, PDISpec);

restore = set_environment(cfg); %#ok<NASGU>
echoframe_mex('init', ReceiveSpec, ReconSpec, PDISpec, ...
              BFStorageSpec, PDIStorageSpec, RFTimeTagStorageSpec, RFStorageSpec);
cleanup = onCleanup(@() release_mex()); %#ok<NASGU>

%% The data
emit('  generating %d distinct random RF buffers of %.0f MiB...\n', cfg.poolSize, bytes.rf / C);
pool = cell(1, cfg.poolSize);
tGen = tic;
rng(20260101, 'twister');
for p = 1:cfg.poolSize
    pool{p} = make_rf(cfg, nEvents);
end
emit('  generated in %.1f s\n', toc(tGen));
compressionRatio = deflate_ratio(pool{1}(1:min(end, 2^21), 1:min(end, 2)));
periodTicks = cfg.txrxPeriodUs / cfg.tickMicroseconds;
tagRows = (0:nEvents - 1)' * cfg.nSamples + 1;

%% The run
emit('\n  %8s %10s %12s %12s %10s\n', 'ensembles', 'written', 'interval', 'cumulative', 'vs need');
emit('  %8s %10s %12s %12s %10s\n', '', 'GiB', 'MiB/s', 'MiB/s', '');

service  = zeros(nBuf, 1);
stage    = nan(nBuf, 1);
ttChecked = 0; ttCorrupted = 0; ttDelayed = 0;
intervals = struct('ensemble', {}, 'writtenGiB', {}, 'intervalMiBs', {}, 'cumulativeMiBs', {}, 'ok', {});
procS = 0; markS = 0; markAt = 0;
turnedAt = NaN; keptUp = false;
needMiBs = needBytesS / C;

for k = 1:nBuf
    idx = mod(k - 1, cfg.poolSize) + 1;
    % Fresh tags in place: the buffer keeps its address, which the pinned host
    % registration of EF_PIN_RF relies on, and no copy of the ensemble is made.
    [tagLo, tagHi] = tag_words((k - 1) * nEvents, nEvents, cfg.nChannels, periodTicks);
    pool{idx}(tagRows, :)     = tagLo;
    pool{idx}(tagRows + 1, :) = tagHi;
    t0 = tic;
    [~, ~] = echoframe_mex('process', pool{idx}, true);
    service(k) = toc(t0);
    procS = procS + service(k);
    markS = markS + service(k);

    try
        T = echoframe_mex('timings');
        stage(k) = T.total;
        rep = echoframe_mex('time_tag_report');
        ttChecked   = ttChecked + double(rep.checked);
        ttCorrupted = ttCorrupted + double(rep.corrupted);
        ttDelayed   = ttDelayed + double(rep.delayed);
    catch
        % A MEX without the timings or the time-tag report. The run is unaffected.
    end

    if mod(k, cfg.reportEvery) == 0 || k == nBuf
        spanMiBs = (k - markAt) * bytes.written / C / max(markS, eps);
        cumMiBs  = k * bytes.written / C / max(procS, eps);
        ok       = spanMiBs >= needMiBs;
        % "Turned" means it kept up and then stopped. A configuration that was
        % behind from the first interval never turned: saying it fell behind
        % after 8 ensembles would invite someone to record 7 and expect them to be fine.
        if ok
            keptUp = true;
        elseif keptUp && isnan(turnedAt)
            turnedAt = k;
        end
        intervals(end + 1) = struct('ensemble', k, 'writtenGiB', k * bytes.written / G, ...
            'intervalMiBs', spanMiBs, 'cumulativeMiBs', cumMiBs, 'ok', ok); %#ok<AGROW>
        emit('  %8d %10.1f %12.0f %12.0f %10s\n', k, k * bytes.written / G, spanMiBs, cumMiBs, ...
            ternary(ok, 'ok', 'BEHIND'));
        markS = 0;
        markAt = k;
    end
end

wstats = echoframe_mex('storage_stats');
release_mex();

%% What it says
% The settled rate is the tail, not the mean: the mean includes the burst the cache
% absorbed at the start, which is not a rate anything can be planned against.
tailFrom   = max(1, round(nBuf * (1 - cfg.settleTail)));
tailService = service(tailFrom:end);
tailN      = numel(tailService);
settledMiBs = tailN * bytes.written / C / max(sum(tailService), eps);
margin     = settledMiBs / needMiBs;

writeS = 0;
if cfg.saveRF && isfield(wstats, 'rf')
    writeS = max(0, wstats.rf.latencyMeanMs) / 1e3;
end
replayTail = ring_replay(tailService, writeS, periodS, dmaS, cfg.nBuffers);
replayAll  = ring_replay(service, writeS, periodS, dmaS, cfg.nBuffers);

if ~keptUp
    verdict = 'does_not_fit';
elseif margin < 1 || replayTail.overruns > 0 || ~replayTail.stable
    verdict = 'not_sustainable';
elseif margin < 1.25 || replayTail.requiredBuffers >= cfg.nBuffers
    verdict = 'marginal';
else
    verdict = 'sustainable';
end

emit('\n  settled %.0f MiB/s over the last %.1f GiB, need %.0f MiB/s (%.2fx)\n', ...
    settledMiBs, tailN * bytes.written / G, needMiBs, margin);
if ~keptUp
    emit(['  never kept up: behind from the first interval, so there is no recording ' ...
         'length\n  at this configuration -- it does not fit at all.\n']);
elseif isnan(turnedAt)
    emit(['  kept up for the whole %.1f GiB. A longer run may still find a limit;\n  ' ...
         'this says the drive holds at least that far.\n'], nBuf * bytes.written / G);
else
    emit('  fell behind after %d ensembles -- %.1f GiB, %.1f s of recording.\n', ...
        turnedAt, turnedAt * bytes.written / G, turnedAt * periodS);
end
emit(['  ring of %d frames: needs %d (frames held up to %.2f s = %.1f periods), ' ...
     '%d overruns in the settled part\n'], cfg.nBuffers, replayTail.requiredBuffers, ...
    replayTail.lifetimeMaxS, replayTail.lifetimeMaxS / periodS, replayTail.overruns);
emit('  DMA at %.0f%% of its link\n', 100 * dmaUtil);
if ttChecked > 0
    emit('  time tags: %d ensembles checked, %d corrupted, %d delayed (the data is synthetic, so both should be 0)\n', ...
        ttChecked, ttCorrupted, ttDelayed);
end
emit('  verdict: %s\n', strrep(verdict, '_', ' '));
if settledMiBs < needMiBs && cfg.saveRF
    emit(['  This configuration cannot be recorded continuously on this volume: it ' ...
         'produces %.0f MiB/s\n  and the drive settles at %.0f. Without RF it writes %.0f MiB/s.\n'], ...
        needMiBs, settledMiBs, (bytes.written - bytes.rf) / periodS / C);
end
report_blocked(wstats, emit);

%% The result
result.verdict = verdict;
result.config = cfg;
result.sequence = struct('nTransmissions', nTX, 'nRepeats', nRepeats, 'nSamples', cfg.nSamples, ...
    'txrxPeriodUs', cfg.txrxPeriodUs, 'nz', double(ReconSpec.nz), 'nx', double(ReconSpec.nx), ...
    'periodS', periodS);
result.bytesPerEnsemble = bytes;
result.savedStreams = struct('rf', cfg.saveRF, 'bf', cfg.saveBF, 'pdi', cfg.savePDI, ...
    'timeTags', cfg.saveRFTimeTag);
result.needMiBPerS = needMiBs;
result.settledMiBPerS = settledMiBs;
result.margin = margin;
result.keptUp = keptUp;
result.turnedAtEnsemble = turnedAt;
result.turnedAtSeconds = turnedAt * periodS;
result.ensembles = nBuf;
result.writtenGiB = nBuf * bytes.written / G;
result.intervals = intervals;
result.serviceMs = service * 1e3;
result.pipelineMs = struct('median', median(stage(~isnan(stage))) * 1e3, ...
    'p99', percentile_of(stage(~isnan(stage)), 99) * 1e3);
result.replay = struct('settled', replayTail, 'all', replayAll, 'writeLatencyS', writeS);
result.dma = struct('bandwidthGiBPerS', cfg.dmaGiBPerS, 'secondsPerEnsemble', dmaS, ...
    'utilization', dmaUtil);
result.timeTags = struct('checked', ttChecked, 'corrupted', ttCorrupted, 'delayed', ttDelayed);
result.rfCompressionRatio = compressionRatio;
result.producerStall = stall_summary(wstats);
result.freeGiBBefore = freeBytes / G;
result.system = struct('matlab', version('-release'), 'computer', computer, ...
    'timestamp', char(datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ss')));

if ~isempty(cfg.resultFile)
    fid = fopen(cfg.resultFile, 'w');
    fwrite(fid, jsonencode(result, 'PrettyPrint', true));
    fclose(fid);
    emit('  result written to %s\n', cfg.resultFile);
end

if cfg.keepFiles
    emit('\n(test files kept in %s)\n', cfgOut);
else
    % Say what happened: local_rmdir warns and carries on when it cannot delete, so
    % announcing success unconditionally would be a lie on exactly the runs that matter.
    local_rmdir(cfgOut);
    if exist(cfgOut, 'dir')
        emit('\nNOTE: %s could not be removed and still holds about %.1f GiB. Delete it by hand.\n', ...
            cfgOut, nBuf * bytes.written / G);
    else
        emit('\n(test files removed)\n');
    end
end
end


%% ---------------------------------------------------------------- local functions ----
function cfg = with_defaults(cfg)
required = {'nSamples', 'nTransmissions', 'nRepeats', 'txrxPeriodUs'};
for k = 1:numel(required)
    if ~isfield(cfg, required{k}) || isempty(cfg.(required{k}))
        error('storage_endurance:missingField', 'cfg.%s is required.', required{k});
    end
end
defaults = struct('nChannels', 128, 'samplingMode', 'BS100BW', 'soundSpeed', 1510, ...
    'extraVoxelsX', 128, 'extraVoxelsZ', 0, 'saveRF', true, 'saveBF', true, ...
    'savePDI', true, 'saveRFTimeTag', true, 'nBuffers', 4, 'dmaGiBPerS', 6, ...
    'preallocate', false, 'pinRF', true, 'slotRings', true, 'enduranceGiB', 400, ...
    'maxBuffers', Inf, 'poolSize', 3, 'settleTail', 0.33, 'reportEvery', 8, ...
    'outputDir', '', 'keepFiles', false, 'resultFile', '', 'quiet', false, ...
    'tickMicroseconds', 25, 'dataModel', 'tissue', 'rfAmplitude', 2000, ...
    'noiseStd', 40, 'hasTimeTags', true);
names = fieldnames(defaults);
for k = 1:numel(names)
    if ~isfield(cfg, names{k}) || isempty(cfg.(names{k})) && ~ischar(defaults.(names{k}))
        cfg.(names{k}) = defaults.(names{k});
    end
end
if mod(cfg.nSamples, 2) ~= 0
    error('storage_endurance:badSamples', 'cfg.nSamples must be even: it holds I and Q.');
end
if cfg.txrxPeriodUs ~= round(cfg.txrxPeriodUs) || cfg.txrxPeriodUs < 10
    error('storage_endurance:badPeriod', 'cfg.txrxPeriodUs must be a whole number of at least 10.');
end
if cfg.nBuffers < 2
    error('storage_endurance:badBuffers', 'cfg.nBuffers must be at least 2.');
end
cfg.saveRF = logical(cfg.saveRF); cfg.saveBF = logical(cfg.saveBF);
cfg.savePDI = logical(cfg.savePDI); cfg.saveRFTimeTag = logical(cfg.saveRFTimeTag);
end


function RF = make_rf(cfg, nEvents)
% One ensemble of RF, [nSamples * nEvents, nChannels] int16, filled in blocks of 64
% events so no double copy of the ensemble exists.
nSamples = cfg.nSamples;
nChannels = cfg.nChannels;
RF = zeros(nEvents * nSamples, nChannels, 'int16');
switch cfg.dataModel
    case 'random'
        A = cfg.rfAmplitude;
        for e0 = 1:64:nEvents
            n = min(64, nEvents - e0 + 1);
            RF((e0 - 1) * nSamples + (1:n * nSamples), :) = ...
                randi([-A, A - 1], n * nSamples, nChannels, 'int16');
        end
    case 'tissue'
        % The same scatterers in every event of the ensemble, modulated slowly over
        % the repeats like a pulsating vessel, plus noise. A fresh pattern for each
        % buffer, so no two buffers of the pool share bytes.
        base = cfg.rfAmplitude * randn(nSamples, nChannels, 'single');
        for e = 0:nEvents - 1
            repeat = floor(e / cfg.nTransmissions);
            m = 1 + 0.05 * sin(2 * pi * repeat / 25);
            RF(e * nSamples + (1:nSamples), :) = ...
                int16(base * m + cfg.noiseStd * randn(nSamples, nChannels, 'single'));
        end
    otherwise
        error('storage_endurance:badModel', 'cfg.dataModel must be ''tissue'' or ''random''.');
end
end


function [lo, hi] = tag_words(firstEvent, nEvents, nChannels, periodTicks)
% The low and high words of valid, continuous hardware time tags, one per event,
% repeated over the channels: a 32-bit counter, low word first, the same on every
% channel, as the hardware writes it into the first two samples of an event.
g = firstEvent + (0:nEvents - 1)';
ticks = mod(floor(g * periodTicks), 2^32);
lo = repmat(typecast(uint16(mod(ticks, 65536)), 'int16'), 1, nChannels);
hi = repmat(typecast(uint16(floor(ticks / 65536)), 'int16'), 1, nChannels);
end


function ratio = deflate_ratio(x)
% Fraction of its size that a fast deflate leaves of a sample. About 1 means the data
% has nothing to compress.
bytes = typecast(x(:), 'int8');
d = java.util.zip.Deflater(1);
d.setInput(bytes);
d.finish();
buf = zeros(numel(bytes) + 1024, 1, 'int8');
n = d.deflate(buf);
d.end();
ratio = double(n) / numel(bytes);
end


function restore = set_environment(cfg)
% The variables effusive sets before it initializes EchoFrame, so the writes under
% test are the writes of acquisition. Restored afterwards.
names = {'EF_PIN_RF', 'EF_STORAGE_SLOT_RINGS_BF', 'EF_STORAGE_SLOT_RINGS_PDI', ...
         'EF_STORAGE_SLOT_RINGS_TIMETAG'};
rings = repmat(logical(cfg.slotRings(:))', 1, 3);          % one flag, or one per stream
values = {char('0' + cfg.pinRF), char('0' + rings(1)), char('0' + rings(2)), ...
          char('0' + rings(3))};
previous = cell(size(names));
for k = 1:numel(names)
    previous{k} = getenv(names{k});
    setenv(names{k}, values{k});
end
restore = onCleanup(@() cellfun(@setenv, names, previous));
end


function p = percentile_of(x, pct)
if isempty(x), p = NaN; return; end
x = sort(x(:));
pos = 1 + (numel(x) - 1) * pct / 100;
lo = floor(pos); hi = ceil(pos);
p = x(lo) + (pos - lo) * (x(hi) - x(lo));
end


function s = stall_summary(w)
s = struct();
for f = {'rf', 'bf', 'pdi', 'timetag'}
    if isfield(w, f{1}) && w.(f{1}).saving
        s.(f{1}) = struct('blockedTotalMs', w.(f{1}).blockedTotalMs, ...
            'blockedMaxMs', w.(f{1}).blockedMaxMs, 'writes', w.(f{1}).writes);
    end
end
end


function report_blocked(w, emit)
% Producer stall per stream, which is the trustworthy number. Not latency:
% completions are only reaped when the next buffer is handed over, so latency
% quantises to the caller's period and reads the same for a 1 GiB stream and a few
% KiB one. blockedTotalMs wraps the actual wait.
emit('\n  producer stall (time storeBuffer spent waiting for a slot):\n');
for f = {'rf', 'bf', 'pdi', 'timetag'}
    if ~isfield(w, f{1}), continue; end
    s = w.(f{1});
    if ~s.saving, continue; end
    emit('    %-8s %9.1f ms total, %8.1f ms worst, %d writes\n', ...
        f{1}, s.blockedTotalMs, s.blockedMaxMs, s.writes);
end
end


function names = stream_names(saved)
all = {'RF', 'BF', 'PDI', 'time tags'};
names = strjoin(all(saved), ' + ');
end


function say_if(quiet, varargin)
if ~quiet
    fprintf(varargin{:});
end
end


function out = ternary(cond, a, b)
if cond, out = a; else, out = b; end
end


function bytes = query_free_bytes(target_path)
% Usable bytes on the volume holding TARGET_PATH, from the nearest folder that exists.
check_path = char(target_path);
while ~isempty(check_path) && ~isfolder(check_path)
    parent = fileparts(check_path);
    if strcmp(parent, check_path), break; end
    check_path = parent;
end
if isempty(check_path) || ~isfolder(check_path)
    check_path = pwd;
end
bytes = double(java.io.File(check_path).getUsableSpace());
end


function release_mex()
% Close the storage files, then drop the module. `clear mex` alone is not enough:
% echoframe_mex calls mexLock, so the storage handles stay open and the files cannot
% be removed. 'destroy' is what closes them, and it is guarded because a run that never
% got as far as initialising has nothing to destroy.
try
    echoframe_mex('destroy');
catch
end
clear mex
end


function local_rmdir(p)
% Best-effort recursive remove: retries briefly, then warns instead of erroring.
if ~exist(p, 'dir'), return; end
msg = '';
for attempt = 1:5
    [ok, msg] = rmdir(p, 's');
    if ok, return; end
    pause(0.3);
end
warning('storage_endurance:cleanup', 'Could not remove %s (%s).', p, strtrim(msg));
end
