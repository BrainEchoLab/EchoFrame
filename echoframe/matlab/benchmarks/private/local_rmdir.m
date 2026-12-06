function local_rmdir(p)
%LOCAL_RMDIR  Best-effort recursive remove: retries briefly, then warns instead of erroring.
if ~exist(p, 'dir'), return; end
msg = '';
for attempt = 1:5
    [ok, msg] = rmdir(p, 's');
    if ok, return; end
    pause(0.3);
end
warning('benchmarks:cleanup', 'Could not remove %s (%s).', p, strtrim(msg));
end
