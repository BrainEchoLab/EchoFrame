function release_mex()
%RELEASE_MEX  Close the storage files, then drop the module.
% `clear mex` alone is not enough: echoframe_mex calls mexLock, so the storage
% handles stay open and the files cannot be removed. 'destroy' closes them. It is
% guarded because a run that never initialised has nothing to destroy.
try
    echoframe_mex('destroy');
catch
    % Not initialised, or already gone: nothing holds a file open.
end
clear mex
end
