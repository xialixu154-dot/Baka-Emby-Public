"""Check a 1-second 24 fps testsrc2 fixture and its Matroska export."""
import json, subprocess, sys
import numpy as np

def packets(path, stream):
    return json.loads(subprocess.check_output([
        "ffprobe", "-v","error","-select_streams",stream,"-show_packets",
        "-show_data_hash","sha256","-show_entries","packet=pts_time,duration_time,data_hash",
        "-of","json",path]))["packets"]

def frames(path):
    data = subprocess.check_output(["ffmpeg","-v","error","-xerror","-i",path,
        "-vf","scale=480:270","-pix_fmt","gray","-f","rawvideo","-"])
    return np.frombuffer(data,np.uint8).reshape((-1,270,480)).astype(float)

a,b=sys.argv[1:]
for stream in ("a","s"):
    left,right=packets(a,stream),packets(b,stream)
    print(stream,len(left),len(right),left[0],right[0],left==right)
    assert left and left==right
x,y=frames(a),frames(b)
assert len(x)==24 and len(y)==48
pts=sorted(float(p["pts_time"]) for p in packets(b,"v"))
err=max(abs(t-i/48) for i,t in enumerate(pts))
print("max PTS error",err)
assert err<=.001
def delta(u,v):
    return np.abs(u-v).mean(axis=(1,2))
same=delta(x,y[::2])
near=np.minimum(delta(x[:-1],y[1:-1:2]),delta(x[1:],y[1:-1:2]))
print("mean luma error originals",same.mean(),"intermediates nearest",near.mean(),"distinct",sum(near>same.max()),"/23")
assert np.all(near>same.max())
