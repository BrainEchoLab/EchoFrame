function r = ring_replay(serviceS, writeS, periodS, dmaS, nBuffers)
%RING_REPLAY  Replay measured per-ensemble times against a hardware that acquires every period.
%
%  R = RING_REPLAY(SERVICES, WRITES, PERIODS, DMAS, NBUFFERS) asks whether the
%  receive ring of NBUFFERS frames would have held, if the hardware had delivered an
%  ensemble every PERIODS seconds and MATLAB had spent SERVICES(k) seconds on
%  ensemble k. It needs no GPU and no MEX, so it can be tested on its own.
%
%  The model, per ensemble k (counting from 0):
%
%    acquisition  runs from k*T to (k+1)*T and fills one frame of the ring
%    DMA          moves the frame to the host, DMAS seconds after the acquisition
%    processing   starts when the frame has arrived AND the previous ensemble is
%                 done, and takes SERVICES(k): beamforming, PDI, queueing the writes
%    write        completes WRITES seconds after processing returns
%    release      the frame is free again once the write has completed
%
%  A frame is needed when the acquisition of the next ensemble starts. If every
%  frame of the ring is still held at that moment, the hardware would overwrite one
%  that has not been released: an OVERRUN, which is a lost or corrupted ensemble in
%  production (the DMA race of the Verasonics paper). The DMA is not added to the
%  processing time: it runs in the background, and enters only as the time the
%  frame is held.
%
%  Inputs:
%    serviceS   vector, seconds MATLAB took per ensemble
%    writeS     scalar, seconds from process() returning to the RF write completing
%    periodS    scalar, seconds between ensembles
%    dmaS       scalar, seconds the DMA of one ensemble takes
%    nBuffers   scalar, frames in the receive ring
%
%  Output struct R:
%    overruns          acquisitions that found every frame still held
%    requiredBuffers   the ring depth that would have held without an overrun
%    lifetimeP50S, lifetimeP99S, lifetimeMaxS
%                      seconds a frame was held, from the start of its acquisition
%    latenessMaxS      the longest an arrived ensemble waited for MATLAB
%    latenessMeanS     the mean wait
%    meanServiceS      mean of SERVICES
%    stable            false when the wait grows from the first quarter to the last
%
%  See also STORAGE_ENDURANCE.

serviceS = serviceS(:);
n = numel(serviceS);
if n == 0
    error('ring_replay:empty', 'There are no service times to replay.');
end

startAcq = (0:n-1)' * periodS;
arrive   = startAcq + periodS + dmaS;
release  = zeros(n, 1);
lateness = zeros(n, 1);
busy     = zeros(n, 1);
finish   = -inf;
released = 0;                     % ensembles before k whose frame is free
overruns = 0;

for k = 1:n
    % Releases only grow with k (finish does, and the write time is constant), so
    % one pointer is enough.
    while released < k - 1 && release(released + 1) <= startAcq(k)
        released = released + 1;
    end
    busy(k) = (k - 1) - released;
    if busy(k) >= nBuffers
        overruns = overruns + 1;
    end
    start       = max(arrive(k), finish);
    lateness(k) = start - arrive(k);
    finish      = start + serviceS(k);
    release(k)  = finish + writeS;
end

lifetime = release - startAcq;
q = max(1, floor(n / 4));

r.overruns        = overruns;
r.requiredBuffers = max(busy) + 1;
r.lifetimeP50S    = percentile(lifetime, 50);
r.lifetimeP99S    = percentile(lifetime, 99);
r.lifetimeMaxS    = max(lifetime);
r.latenessMaxS    = max(lateness);
r.latenessMeanS   = mean(lateness);
r.meanServiceS    = mean(serviceS);
% Stable: the wait of the last quarter is not meaningfully longer than the first.
r.stable          = mean(lateness(end-q+1:end)) <= mean(lateness(1:q)) + 0.5 * periodS;
end


function p = percentile(x, pct)
% Linear-interpolated percentile without the Statistics Toolbox.
x = sort(x(:));
n = numel(x);
pos = 1 + (n - 1) * pct / 100;
lo = floor(pos);
hi = ceil(pos);
p = x(lo) + (pos - lo) * (x(hi) - x(lo));
end
