function bytes = query_free_bytes(target_path)
%QUERY_FREE_BYTES  Usable bytes on the volume holding TARGET_PATH.
% Same java.io.File approach echoframe_disk_monitor uses; walks up to the nearest
% folder that exists, since the target may not have been created yet.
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
