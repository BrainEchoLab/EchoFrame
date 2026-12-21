% verify_ring_replay_headless - The receive-ring replay of the storage endurance benchmark.
%
% ring_replay asks how much a ring of nBuffers frames would have delayed the
% acquisition, given the per-ensemble times measured by storage_endurance. It is plain arithmetic, so it is
% checked here against cases worked out by hand, with no MEX and no GPU.
%
% Prereq: ECHOFRAME_PATH env var. Errors out (non-zero exit) on any FAIL.

ECHOFRAME_PATH = getenv('ECHOFRAME_PATH');
addpath(genpath(fullfile(ECHOFRAME_PATH)));
check_echoframe_path(ECHOFRAME_PATH);

pass = true;
T = 0.6;

%% Fast processing never delays
r = ring_replay(0.1 * ones(20, 1), 0, T, 0, 4);
pass = check('fast processing never delays', r.delayed == 0 && r.lostS == 0) && pass;
pass = check('... and the run lasts its ensembles', abs(r.durationS - 20 * T) < 1e-12) && pass;

%% Two buffers absorb an ensemble shorter than two periods
% Ensemble 5 (from 0) is transferred at 3.6 s and done at 4.6 s; its frame is needed
% again when ensemble 7 ends, at 4.8 s.
s = 0.1 * ones(20, 1);
s(6) = 1.0;
r = ring_replay(s, 0, T, 0, 2);
pass = check('two buffers absorb an ensemble of under two periods', r.delayed == 0) && pass;

%% A longer one delays the acquisition by how much longer it is
% Done at 4.9 s, so the transfer of ensemble 7 waits 0.1 s.
s(6) = 1.3;
r = ring_replay(s, 0, T, 0, 2);
pass = check('an ensemble of over two periods delays one transfer by 0.1 s', ...
             r.delayed == 1 && abs(r.lostS - 0.1) < 1e-12) && pass;

%% The write queue bounds how long a write holds its frame
% Processing ensemble k + 2 waits for write k, so a 1.5 s write cannot hold its frame
% past the 2.4 s a ring of 4 allows.
r = ring_replay(0.1 * ones(20, 1), 1.5, T, 0, 4);
pass = check('the write queue bounds how long a write holds its frame', r.delayed == 0) && pass;

%% The DMA delays processing, not the next acquisition
r = ring_replay(0.3 * ones(20, 1), 0, T, 0.2, 2);
pass = check('a DMA that fits in the period delays nothing', r.delayed == 0) && pass;

%% Processing slower than the acquisition delays every ensemble
% The acquisition waits 0.3 s for every 0.9 s of processing: 20 s a minute.
r = ring_replay(0.9 * ones(200, 1), 0, T, 0, 2);
pass = check('processing slower than the acquisition delays nearly every ensemble', r.delayed > 190) && pass;
pass = check('... losing a third of the time', abs(60 * r.lostS / r.durationS - 20) < 0.5) && pass;

%% Inputs
pass = check('no service times is an error', throws(@() ring_replay([], 0, T, 0, 2))) && pass;
pass = check('a ring of one is an error', throws(@() ring_replay(0.1, 0, T, 0, 1))) && pass;

fprintf('\n==== %s ====\n', ternary(pass, 'ALL CHECKS PASSED', 'SOME CHECKS FAILED'));
if ~pass
    error('verify_ring_replay_headless:failures', 'The ring replay is wrong (see above).');
end

%% ---------------------------------------------------------------- local functions ----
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
