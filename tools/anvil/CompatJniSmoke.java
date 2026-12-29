package ani.baka;
import java.nio.ByteBuffer;
class Anvil {
  native int compute(String src,FrameEncoder encoder,String dir,int n,int d,int w,int h);
  native void reset(); native void cancel(); native String lastNativeError();
  public static void main(String[] args) {
    System.load(args[0]);
    Anvil a=new Anvil();
    for (int mode :new int[]{1,0,2,0}) {
      int w=mode==2?1280:640,h=mode==2?720:360, n=mode==2?24000:30,d=mode==2?1001:1;
      String input=mode==2?args[2]:args[1];
      a.reset();FrameEncoder e=new FrameEncoder(w,h,mode,n,d,a);
      try{
        int result=a.compute(input,e,"",n,d,w,h);
        if(mode==1){if(result!=0||e.count!=1)throw new AssertionError("cancel");}
        else if(mode==2)throw new AssertionError("expected failure");
        else if(result<2||e.count!=2*result-1)throw new AssertionError(a.lastNativeError());
      }catch(IllegalStateException ex){if(mode!=2||!ex.getMessage().equals("injected failure"))throw ex;}
    }
    System.out.println("PASS: dynamic 640x360/1280x720 JNI direct buffers, padded planar chroma, NTSC PTS, cancellation and repeat");
  }
}
class FrameEncoder{
  final int w,h,mode,n,d;int count=0;
  final Anvil a;final ByteBuffer y,u;
  FrameEncoder(int w,int h,int mode,int n,int d,Anvil a){this.w=w;this.h=h;this.mode=mode;this.n=n;this.d=d;this.a=a;
    y=ByteBuffer.allocateDirect((w+32)*h);u=ByteBuffer.allocateDirect((w+32)*h/2);}
  native boolean copyPlane(ByteBuffer f,int plane,ByteBuffer dst,int row,int pixel);
  void consume(ByteBuffer f,long pts){
    if(f.capacity()!=w*h*3/2||pts!=(count*1000000L*d+n)/(2L*n))throw new AssertionError("capacity or time");
    if(copyPlane(f,0,u,w,1))throw new AssertionError("bad capacity");
    if(!copyPlane(f,0,y,w+32,1)||!copyPlane(f,1,u,w+32,2)||!copyPlane(f,2,u.duplicate().position(1).slice(),w+32,2))throw new AssertionError("copy");
    int px=w/4,py=h/4;
    if(y.get(py*(w+32)+px)!=f.get(py*w+px)||u.get(py*(w+32)+2*px)!=f.get(w*h+py*w/2+px)||u.get(py*(w+32)+2*px+1)!=f.get(w*h*5/4+py*w/2+px))throw new AssertionError("plane pixels");
    count++;
    if(mode==1)a.cancel(); if(mode==2)throw new IllegalStateException("injected failure");
  }
}
