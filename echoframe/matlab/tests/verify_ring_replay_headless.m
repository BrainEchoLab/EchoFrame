% verify_ring_replay_headless - The receive-ring replay of the storage endurance benchmark.
%
% ring_replay asks whether a ring of nBuffers frames would have held, given the
% per-ensemble times measured by storage_endurance. It is plain arithmetic, so it is
% checked here against cases worked out by hand, with no MEX and no GPU.
%
% Prereq: ECHOFRAME_PATH env var. Errors out (non-zero exit) on any FAIL.

ECHOFRAME_PATH = getenv('ECHOFRAME_PATH');
addpath(genpath(fullfile(ECHOFRAME_PATH)));
check_echoframe_path(ECHOFRAME_PATH);

pass = true;
n = 200;
T = 1;

%% The ping-pong case: a frame is held for less than one period
% held = T (acquisition) + DMA + processing + write = 1.6 s, and the next acquisition
% starts at T, so one earlier frame is still held then: two frames are needed.
r = ring_replay(0.3 * ones(n, 1), 0.1, T, 0.2, 2);
pass = check('held less than a period: two frames hold it', r.overruns == 0 && r.requiredBuffers == 2) && pass;
r = ring_replay(0.3 * ones(n, 1), 0.1, T, 0.2, 1);
pass = check('one frame is not enough, and every acquisition after the first overruns', ...
             r.overruns == n - 1 && r.requiredBuffers == 2) && pass;

%% A frame held for more than a period needs a third frame
% DMA + processing + write = 1.5 s, so two earlier frames are held at each start.
r = ring_replay(1.0 * ones(n, 1), 0.3, T, 0.2, 3);
pass = check('held 1.5 periods beyond the acquisition: three frames hold it', ...
             r.overruns == 0 && r.requiredBuffers == 3) && pass;
r = ring_replay(1.0 * ones(n, 1), 0.3, T, 0.2, 2);
pass = check('the same with two frames overruns', r.overruns > 0) && pass;

%% The lifetime of a frame
r = ring_replay(0.3 * ones(n, 1), 0.1, T, 0.2, 4);
pass = check('a frame is held T + DMA + processing + write', ...
             abs(r.lifetimeP50S - 1.6) < 1e-12 && abs(r.lifetimeMaxS - 1.6) < 1e-12) && pass;
pass = check('nothing waits for MATLAB when processing is faster than the period', ...
             r.latenessMaxS == 0 && r.stable) && pass;

%% Processing slower than the period: the wait grows without bound
r = ring_replay(1.2 * ones(n, 1), 0.0, T, 0.0, 4);
pass = check('1.2 periods of processing per period: not stable', ~r.stable) && pass;
pass = check('... and the ring overruns whatever its depth, given long enough', r.overruns > 0) && pass;
r = ring_replay(1.2 * ones(5, 1), 0.0, T, 0.0, 4);
pass = check('... but a short run of it fits in four frames', r.overruns == 0) && pass;

%% The DMA is not processing time
% It delays when a frame is available, not how long MATLAB takes, so it does not make
% a stable system unstable, only holds frames longer.
r1 = ring_replay(0.5 * ones(n, 1), 0.1, T, 0.0, 4);
r2 = ring_replay(0.5 * ones(n, 1), 0.1, T, 0.4, 4);
pass = check('a longer DMA holds frames longer', r2.lifetimeP50S > r1.lifetimeP50S) && pass;
pass = check('... without making processing wait', r2.latenessMaxS == 0 && r2.stable) && pass;

%% One slow ensemble among fast ones
s = 0.3 * ones(n, 1);
s(50) = 2.6;                              % a stall of two and a half periods
r = ring_replay(s, 0.1, T, 0.2, 4);
pass = check('a stall that fits in the ring is absorbed', r.overruns == 0 && r.stable) && pass;
pass = check('... and shows as the lateness of what waited behind it', r.latenessMaxS > 1) && pass;
s(50) = 9.0;
r = ring_replay(s, 0.1, T, 0.2, 4);
pass = check('a stall longer than the ring can hide overruns', r.overruns > 0) && pass;
pass = check('... and the replay recovers afterwards', r.stable) && pass;

%% Inputs
pass = check('no service times is an error', throws(@() ring_replay([], 0, T, 0, 2))) && pass;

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
