import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:baka/sharing/shared_library_client.dart';
import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

bool _active=false;
bool get offlineShareTransferActive=>_active;
class SharedTransferPaused implements Exception { const SharedTransferPaused(); }
class SharedTransferControl {
  bool _cancelled=false;
  bool get cancelled=>_cancelled;
  void pause()=>_cancelled=true;
}
typedef SharedTransferProgress=void Function(int received,int total);

/// A complete verified original over the authenticated shared session. The
/// app-private journal contains only chunk digests; no endpoint/credential.
class OfflineSharedTransfer {
  const OfflineSharedTransfer();
  static String stableId(SharedLibraryClient client, SharedLibraryItem item)=>
    sha256.convert(utf8.encode(item.resumeId != null && item.resumeRevision != null
      ? 'baka-share-v2:${item.resumeId}'
      : 'baka-share-v1:${client.pairing.fingerprint}:${item.id}:${item.size}')).toString();
  static const _exts={'.mp4','.m4v','.mov','.mkv','.webm','.avi','.ts','.m2ts','.flv','.wmv','.rm','.rmvb','.mpg','.mpeg','.3gp','.vob'};
  static const _chunk=SharedLibraryClient.verifiedChunkSize;
  static const _digestBytes=32;
  static const _reserve=32*1024*1024;
  static final _partialName=RegExp(r'^shared-([a-f0-9]{64})\.part$');
  static final _completedName=RegExp(r'^shared-([a-f0-9]{64})(\.[a-z0-9]+)$');

  Future<List<(File,File?,File?,int)>> _incomplete(Directory directory) async {
    if(!await directory.exists())return const [];
    final entries=await directory.list(followLinks:false).toList();
    final completed=<String>{};
    for(final entry in entries){
      final match=_completedName.firstMatch(p.basename(entry.path));
      if(match!=null&&_exts.contains(match.group(2)))completed.add(match.group(1)!);
    }
    final result=<(File,File?,File?,int)>[];
    for(final entry in entries){
      final match=_partialName.firstMatch(p.basename(entry.path));
      if(match==null||completed.contains(match.group(1))||
        await FileSystemEntity.type(entry.path,followLinks:false)!=FileSystemEntityType.file)continue;
      final part=File(entry.path);
      final journal=File(p.join(directory.path,'shared-${match.group(1)}.digests'));
      final regular=await FileSystemEntity.type(journal.path,followLinks:false)==FileSystemEntityType.file;
      final revision=File(p.join(directory.path,'shared-${match.group(1)}.revision'));
      final revisionRegular=await FileSystemEntity.type(revision.path,followLinks:false)==FileSystemEntityType.file;
      result.add((part,regular?journal:null,revisionRegular?revision:null,
        await part.length()+(regular?await journal.length():0)+(revisionRegular?await revision.length():0)));
    }
    return result;
  }
  Future<({int count,int bytes})> incompleteSummary(Directory directory) async{
    if(_active)throw const SharedLibraryException('请先暂停当前接收');
    final rows=await _incomplete(directory);
    return(count:rows.length,bytes:rows.fold<int>(0,(n,r)=>n+r.$4));
  }
  Future<int> clearIncomplete(Directory directory) async{
    if(_active)throw const SharedLibraryException('请先暂停当前接收');
    _active=true;
    var removed=0;
    try{
      for(final(part,journal,revision,_) in await _incomplete(directory)){
        if(await FileSystemEntity.type(part.path,followLinks:false)!=FileSystemEntityType.file)continue;
        await part.delete(); removed++;
        if(journal!=null&&await FileSystemEntity.type(journal.path,followLinks:false)==FileSystemEntityType.file)await journal.delete();
        if(revision!=null&&await FileSystemEntity.type(revision.path,followLinks:false)==FileSystemEntityType.file)await revision.delete();
      }
      return removed;
    }finally{_active=false;}
  }

  Future<String> receive({
    required SharedLibraryClient client,required SharedLibraryItem item,
    required Directory directory,required Future<int> Function() availableBytes,
    required SharedTransferControl control,required SharedTransferProgress onProgress,
    required Future<bool> Function(String path,String stableId) adopt,
    Future<void> Function()? beginForeground,Future<void> Function()? endForeground,
    DownloadBandwidthGovernor? bandwidth,void Function(String reason)? onWaiting,
  }) async{
    if(_active)throw const SharedLibraryException('已有正在接收的影片');
    if(item.size<=0)throw const SharedLibraryException('文件长度无效');
    _active=true;
    final limiter=bandwidth??DownloadBandwidthGovernor.instance;
    final id=stableId(client,item);
    final ext=p.extension(item.filename).toLowerCase();
    if(!_exts.contains(ext)){_active=false;throw const SharedLibraryException('暂不支持此视频文件类型');}
    final finalFile=File(p.join(directory.path,'shared-$id$ext'));
    final part=File(p.join(directory.path,'shared-$id.part'));
    final journal=File(p.join(directory.path,'shared-$id.digests'));
    final revision=File(p.join(directory.path,'shared-$id.revision'));
    RandomAccessFile? writer,hashes;
    var foregroundRequested=false;
    try{
      if(beginForeground!=null){foregroundRequested=true;await beginForeground();}
      if(control.cancelled)throw const SharedTransferPaused();
      await directory.create(recursive:true);
      for(final file in [finalFile,part,journal,revision]){
        final type=await FileSystemEntity.type(file.path,followLinks:false);
        if(type!=FileSystemEntityType.notFound&&type!=FileSystemEntityType.file)throw const SharedLibraryException('缓存文件状态异常');
      }
      // A different revision must not truncate, overwrite or silently start
      // from zero. The user may explicitly clear this unfinished copy.
      if(await finalFile.exists()&&!await journal.exists()){
        throw const SharedLibraryException('此影片已接收，请查看本机下载记录');
      }
      final remoteRevision=item.resumeRevision;
      if(remoteRevision!=null){
        final existing=await part.exists()||await finalFile.exists();
        if(existing){
          if(!await revision.exists()||await revision.length()!=64||
              await revision.readAsString()!=remoteRevision){
            throw const SharedLibraryException('对方原文件已变更或续传记录不完整，已保留本机文件', fault: SharedLibraryFault.sourceRevision);
          }
        }else{
          await revision.writeAsString(remoteRevision,flush:true);
        }
      }
      if(await finalFile.exists()){
        if(!await journal.exists()||await finalFile.length()!=item.size||
          await _verifiedPrefix(finalFile,journal,item.size,control,onProgress,limiter,onWaiting)!=item.size)
          throw const SharedLibraryException('此影片已存在或缓存状态异常，请查看下载记录');
        if(remoteRevision!=null)await _proveRemotePrefix(client,item,journal,item.size,limiter,control,onWaiting);
        if(!await adopt(finalFile.path,id))throw const SharedLibraryException('影片已接收，加入缓存失败，请重试');
        try{await journal.delete();}catch(_){}
        if(remoteRevision!=null){try{await revision.delete();}catch(_){}}
        return finalFile.path;
      }
      if(!await part.exists())await part.create();
      if(!await journal.exists())await journal.create();
      var received=await _verifiedPrefix(part,journal,item.size,control,onProgress,limiter,onWaiting);
      if(remoteRevision!=null&&received>0){
        await _proveRemotePrefix(client,item,journal,received,limiter,control,onWaiting);
      }
      final disk=await availableBytes();
      final chunksLeft=(item.size-received+_chunk-1)~/_chunk;
      if(disk<item.size-received+chunksLeft*_digestBytes+_reserve)throw const SharedLibraryException('手机剩余空间不足', fault: SharedLibraryFault.diskSpace);
      writer=await part.open(mode:FileMode.append);
      hashes=await journal.open(mode:FileMode.append);
      final count=received==item.size?(received+_chunk-1)~/_chunk:received~/_chunk;
      await writer.truncate(received);await writer.setPosition(received);
      await hashes.truncate(count*_digestBytes);await hashes.setPosition(count*_digestBytes);
      onProgress(received,item.size);
      while(received<item.size){
        if(control.cancelled)throw const SharedTransferPaused();
        final length=min(_chunk,item.size-received);
        final bytes=await _readBlock(client,item,received,length,limiter,control,onWaiting);
        if(control.cancelled)throw const SharedTransferPaused();
        if(bytes.length!=length)throw const SharedLibraryException('接收文件长度异常');
        // Commit data before digest, so torn tail never resumes as verified.
        await writer.writeFrom(bytes);await writer.flush();
        await hashes.writeFrom(sha256.convert(bytes).bytes);await hashes.flush();
        received+=length;onProgress(received,item.size);
      }
      if(control.cancelled)throw const SharedTransferPaused();
      if(await writer.length()!=item.size||await hashes.length()!=((item.size+_chunk-1)~/_chunk)*_digestBytes)
        throw const SharedLibraryException('接收结果校验失败');
      await writer.close();writer=null;
      await hashes.close();hashes=null;
      if(await finalFile.exists())throw const SharedLibraryException('目标缓存已存在');
      await part.rename(finalFile.path);
      if(!await adopt(finalFile.path,id))throw const SharedLibraryException('影片已接收，加入缓存失败，请重试');
      try{await journal.delete();}catch(_){}
      if(remoteRevision!=null){try{await revision.delete();}catch(_){}}
      return finalFile.path;
    }finally{
      try{await writer?.close();}catch(_){}
      try{await hashes?.close();}catch(_){}
      if(foregroundRequested){try{await endForeground?.call();}catch(_){}}
      _active=false;
    }
  }

  /// Preserve 4MiB journal blocks. Under playback demand, gated 128KiB
  /// subranges bound competing traffic; an existing request may finish.
  Future<Uint8List> _readBlock(SharedLibraryClient client,SharedLibraryItem item,
      int offset,int length,DownloadBandwidthGovernor limiter,SharedTransferControl control,
      void Function(String)? onWaiting) async{
    const activeRange=128*1024;
    final block=Uint8List(length);
    var received=0;
    var retrySteps=5;
    while(received<length){
      if(control.cancelled)throw const SharedTransferPaused();
      final policy=limiter.policy;
      final active=policy.hold||policy.bytesPerSecond!=null;
      final count=min(length-received,active?activeRange:_chunk);
      if(policy.hold)onWaiting?.call('本机播放优先，等待缓冲');
      else if(active)onWaiting?.call('本机播放优先，限速接收');
      final allowed=await limiter.permit(count,isCancelled:()=>control.cancelled);
      if(!allowed||control.cancelled)throw const SharedTransferPaused();
      final now=limiter.policy;
      if(now.hold||(now.bytesPerSecond!=null&&count>activeRange))continue;
      try{
        final bytes=await client.readVerifiedChunk(item,offset+received,count);
        if(control.cancelled)throw const SharedTransferPaused();
        if(bytes.length!=count)throw const SharedLibraryException('接收文件长度异常');
        block.setRange(received,received+count,bytes);
        received+=count;retrySteps=5;
      }on SharedTransferDeferred catch(wait){
        onWaiting?.call(wait.playback?'对方播放优先，等待接收':'共享手机繁忙，等待接收');
        for(var i=0;i<retrySteps;i++){
          if(control.cancelled)throw const SharedTransferPaused();
          await Future<void>.delayed(const Duration(milliseconds:200));
        }
        retrySteps=min(25,retrySteps*2);
      }
    }
    return block;
  }
  Future<void> _waitForVerification(
      DownloadBandwidthGovernor limiter,SharedTransferControl control,
      void Function(String)? onWaiting) async{
    while(limiter.policy.hold||limiter.policy.bytesPerSecond!=null){
      if(control.cancelled)throw const SharedTransferPaused();
      onWaiting?.call('本机播放优先，等待续传校验');
      await Future<void>.delayed(const Duration(milliseconds:200));
    }
    if(control.cancelled)throw const SharedTransferPaused();
  }

  Future<void> _proveRemotePrefix(SharedLibraryClient client,SharedLibraryItem item,
      File journal,int verified,DownloadBandwidthGovernor limiter,SharedTransferControl control,
      void Function(String)? onWaiting) async{
    final hashes=await journal.open();
    try{
      var checked=0;
      while(checked<verified){
        await _waitForVerification(limiter,control,onWaiting);
        final length=min(verified-checked,SharedLibraryClient.maxDigestRange);
        final count=(length+_chunk-1)~/_chunk;
        final local=await hashes.read(count*_digestBytes);
        if(local.length!=count*_digestBytes)throw const SharedLibraryException('续传记录不完整，已保留本机文件');
        final expected=sha256.convert(local).toString();
        var backoff=5;
        while(true){
          await _waitForVerification(limiter,control,onWaiting);
          try{
            onWaiting?.call('正在确认已下载部分，无需重新传输');
            final actual=await client.readPrefixDigest(item,checked,length);
            if(control.cancelled)throw const SharedTransferPaused();
            if(actual!=expected)throw const SharedLibraryException('原文件内容已变更，已保留本机下载进度', fault: SharedLibraryFault.sourceDigest);
            break;
          }on SharedTransferDeferred catch(wait){
            onWaiting?.call(wait.playback?'对方播放优先，等待续传校验':'共享手机繁忙，等待续传校验');
            for(var i=0;i<backoff;i++){
              if(control.cancelled)throw const SharedTransferPaused();
              await Future<void>.delayed(const Duration(milliseconds:200));
            }
            backoff=min(25,backoff*2);
          }
        }
        checked+=length;
      }
    }finally{await hashes.close();}
  }

  Future<int> _verifiedPrefix(File part,File journal,int total,SharedTransferControl control,SharedTransferProgress progress,
      DownloadBandwidthGovernor limiter,void Function(String)? onWaiting) async{
    final data=await part.open();
    RandomAccessFile? hashes;
    try{
      hashes=await journal.open();
      final length=await data.length();
      final records=(await hashes.length())~/_digestBytes;
      var verified=0;
      for(var i=0;i<records&&verified<total;i++){
        await _waitForVerification(limiter,control,onWaiting);
        final n=min(_chunk,total-verified);
        if(length-verified<n)break;
        final bytes=await data.read(n);
        final digest=await hashes.read(_digestBytes);
        if(bytes.length!=n||digest.length!=_digestBytes||!_same(sha256.convert(bytes).bytes,digest))break;
        verified+=n;progress(verified,total);
      }
      return verified;
    }finally{await data.close();await hashes?.close();}
  }
  static bool _same(List<int> a,Uint8List b){
    if(a.length!=b.length)return false;
    var x=0;
    for(var i=0;i<a.length;i++){x|=a[i]^b[i];}
    return x==0;
  }
}
