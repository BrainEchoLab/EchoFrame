function r = ring_replay(serviceS, writeS, periodS, dmaS, nBuffers)
%RING_REPLAY  Replay measured per-ensemble times against the Verasonics receive ring.
%
%  R = RING_REPLAY(SERVICES, WRITES, PERIODS, DMAS, NBUFFERS) asks how much a ring of
%  NBUFFERS frames would have delayed the acquisition, if the hardware acquired an
%  ensemble every PERIODS seconds and MATLAB spent SERVICES(k) seconds on ensemble k.
%  It needs no GPU and no MEX, so it can be tested on its own.
%
%  The model, per ensemble k (counting from 0):
%
%    acquisition  runs for PERIODS into the Vantage's own memory
%    transfer     at its end (transferToHost), into frame mod(k, NBUFFERS) of the
%                 ring, once that frame is free; the next acquisition starts then
%    processing   starts DMAS after the transfer AND once the previous ensemble is
%                 done, and takes SERVICES(k): beamforming, PDI, queueing the writes
%    release      the frame is free once its RF write ends: WRITES after processing
%                 returns, and at the latest when processing ensemble k + NBUFFERS - 2
%                 returns, since the writer keeps at most NBUFFERS - 1 RF writes
%                 queued. With 2 buffers processing returns only once its own RF is
%                 written, so SERVICES already holds the write.
%
%  VSX waits for a frame still in use (waitForProcessing), so a slow write delays
%  the acquisition: it does not overwrite RF. On a Vantage with EchoFrame's writer, a
%  run whose RF writes took up to 5 periods with 4 buffers, verified by
%  EF_STORAGE_VERIFY, lost time and no data. The DMA is not added to the processing
%  time: it overlaps the next acquisition.
%
%  Inputs:
%    serviceS   vector, seconds MATLAB took per ensemble
%    writeS     scalar, seconds from process() returning to the RF write completing
%    periodS    scalar, seconds between ensembles
%    dmaS       scalar, seconds the DMA of one ensemble takes
%    nBuffers   scalar, frames in the receive ring, also the RF write queue depth
%
%  Output struct R:
%    delayed     ensembles whose transfer waited for a frame
%    lostS       acquisition time lost to those waits [s]
%    ensembles   ensembles replayed
%    durationS   acquisition time of the replayed ensembles, the time lost included
%    buffers     NBUFFERS
%
%  See also STORAGE_ENDURANCE.

serviceS = serviceS(:);
n = numel(serviceS);
if n == 0
    error('ring_replay:empty', 'There are no service times to replay.');
end
if periodS <= 0
    error('ring_replay:badPeriod', 'The period must be positive.');
end
if nBuffers < 2
    error('ring_replay:badBuffers', 'The ring needs at least 2 buffers.');
end

release  = zeros(n, 1);
wait     = zeros(n, 1);
acquired = periodS;               % end of the acquisition of the first ensemble
finish   = -inf;
for k = 1:n
    freeAt = -inf;
    if k > nBuffers
        freeAt = release(k - nBuffers);
    end
    transfer   = max(acquired, freeAt);
    wait(k)    = transfer - acquired;
    finish     = max(transfer + dmaS, finish) + serviceS(k);
    release(k) = finish + writeS;
    % This processing waited for the write queued nBuffers - 2 ensembles before.
    waitedFor = k - (nBuffers - 2);
    if waitedFor >= 1
        release(waitedFor) = min(release(waitedFor), finish);
    end
    % The next acquisition follows the transfer in the sequence.
    acquired = transfer + periodS;
end

r.delayed   = nnz(wait > 1e-9);
r.lostS     = sum(wait);
r.ensembles = n;
r.durationS = n * periodS + sum(wait);
r.buffers   = nBuffers;
end
