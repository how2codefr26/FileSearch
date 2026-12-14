import Foundation
import CoreServices

final class IndexService:@unchecked Sendable {
    let queue=DispatchQueue(label:"local.filesearch.index",qos:.utility)
    let directory:URL;let sampleRoot:String;let sampleRevision:String?;let includeSample:Bool
    var onUpdate:(([RootScope],SearchSnapshot?,String,[AccessGap])->Void)?
    private var store:IndexStore?;private var roots=[RootScope]();private var snapshot:SearchSnapshot?
    private var stream:FSEventStreamRef?;private var dirty=Set<String>();private var latest:UInt64=0;private var paused=false;private var scheduled:DispatchWorkItem?
    private var failed=[AccessGap]();private var stopping=false;private var notifiedHistory=false;private var watching=false
    // Adaptive coalescing: a burst of events stretches the reconcile window instead
    // of rewriting the whole snapshot once per event.
    private var reconcileStreak=0;private var lastReconcileEnd=Date.distantPast;private var changedBatches=0
    init(directory:URL,sampleRoot:String,sampleRevision:String?=nil,includeSample:Bool=true){self.directory=directory;self.sampleRoot=sampleRoot;self.sampleRevision=sampleRevision;self.includeSample=includeSample}
    func emit(_ state:String){let r=roots,s=snapshot,f=failed;let label=(!watching && roots.contains(where:{!$0.needsSelection})) ? state+" · 通知不可用，请手动核对":state;DispatchQueue.main.async{[weak self] in self?.onUpdate?(r,s,label,f)}}

    private func loadRoots(_ store: IndexStore) throws {
        roots = try store.roots()
        for i in roots.indices {
            let identity = roots[i].identity
            roots[i].needsSelection = identity == nil || selectedDirectoryID(roots[i].path, excluding: [directory.path]) != identity
        }
        failed = roots.filter(\.needsSelection).map { AccessGap(path: $0.path, reason: .unconfirmed) }
    }

    // A legacy generation alone cannot establish which scanning rules produced its rows.
    private func scopeStamp(_ generation: UInt64) -> String {
        let unavailable = roots.filter(\.needsSelection).map { String($0.id) }.joined(separator: ",")
        return "fd1/\(generation)/\(unavailable)"
    }

    func start(){queue.async{[self] in
        do{
            let s=try IndexStore(directory:directory);store=s
            // The app no longer enrols the bundled sample folder by default. The
            // library still supports it behind `includeSample` so smoke tests and
            // users who explicitly opted in keep working.
            if includeSample {
                if s.meta("initialized")==nil {try s.addRoot(sampleRoot,sample:true);if let sampleRevision{try s.setMeta("sample_revision",sampleRevision)}}
                // Only generated sample scopes migrate. User-added roots and files are untouched.
                if let sampleRevision {
                    let samples=try s.roots().filter{$0.sample}
                    let sampleID = selectedDirectoryID(sampleRoot, excluding: [directory.path])
                    if !samples.isEmpty && (s.meta("sample_revision") != sampleRevision || samples.contains{$0.path != sampleRoot || ($0.identity == nil && sampleID != nil)}) {
                        for root in samples{try s.removeRoot(root.id)}
                        try s.addRoot(sampleRoot,sample:true,identity:sampleID)
                    }
                    try s.setMeta("sample_revision",sampleRevision)
                }
            } else {
                // Drop any sample root left by an older build so it never reappears.
                for root in try s.roots() where root.sample { try s.removeRoot(root.id) }
            }
            try s.setMeta("initialized","1")
            snapshot = try s.withWriteTransaction {
                try loadRoots(s)
                latest = UInt64(s.meta("event_id") ?? "0") ?? 0
                let generation = s.generation
                guard s.meta("verified_scope_generation") == scopeStamp(generation),
                      s.meta("baseline_complete") == "1" else { return nil }
                let cache = try? SearchSnapshot(url: directory.appendingPathComponent("snapshot.bin"), allowLegacy: false)
                if let cache, cache.generation == generation { return cache }
                return try s.writeSnapshot()
            }
            if snapshot != nil { emit("正在核对退出期间的变化…") }
            if !startStream(since:snapshot==nil ? UInt64(kFSEventStreamEventIdSinceNow):latest){emit("文件通知不可用；可手动重新核对目录。")}
            if snapshot==nil {latest=FSEventsGetCurrentEventId();rescanAll()}else if roots.isEmpty{emit("请添加搜索目录。")}
            else if roots.allSatisfy(\.needsSelection) { emit(trf("有 %d 个目录需要重新选择才能恢复搜索。", roots.count)) }
        }catch{emit("索引无法载入：\(error)")}
    }}
    private func startStream(since:UInt64)->Bool{
        let paths = roots.filter { !$0.needsSelection }.map(\.path)
        stopStream();guard !paths.isEmpty else{return true};notifiedHistory=false
        var context=FSEventStreamContext(version:0,info:Unmanaged.passUnretained(self).toOpaque(),retain:nil,release:nil,copyDescription:nil)
        stream=FSEventStreamCreate(nil,{_,info,n,paths,flags,ids in
            let owner=Unmanaged<IndexService>.fromOpaque(info!).takeUnretainedValue();let p=paths.assumingMemoryBound(to:UnsafePointer<CChar>.self)
            for i in 0..<n {owner.received(String(cString:p[i]),flags:flags[i],id:ids[i])}
        },&context,paths as CFArray,since,0.10,FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents|kFSEventStreamCreateFlagWatchRoot|kFSEventStreamCreateFlagNoDefer))
        guard let stream else{return false};FSEventStreamSetDispatchQueue(stream,queue);watching=FSEventStreamStart(stream);return watching
    }
    private func stopStream(){watching=false;if let stream{FSEventStreamStop(stream);FSEventStreamInvalidate(stream);FSEventStreamRelease(stream);self.stream=nil}}
    private func received(_ path:String,flags:UInt32,id:UInt64){
        guard !stopping else{return}
        if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
            notifiedHistory=true;if dirty.isEmpty && snapshot != nil{emit(failed.isEmpty ? "范围已核对":"部分位置不可访问")};return
        }
        if path==directory.path || path.hasPrefix(directory.path+"/"){return}
        latest=max(latest,id)
        let all=UInt32(kFSEventStreamEventFlagMustScanSubDirs|kFSEventStreamEventFlagUserDropped|kFSEventStreamEventFlagKernelDropped|kFSEventStreamEventFlagEventIdsWrapped|kFSEventStreamEventFlagRootChanged)
        if flags & all != 0 {for r in roots{dirty.insert(r.path)}}else{
            for r in roots where containsPath(r.path, path) {
                let parent=(path as NSString).deletingLastPathComponent;dirty.insert(parent.count>=r.path.count ? parent:r.path)
            }
        }
        // Grow the coalescing window while events keep arriving; reset after a quiet gap.
        reconcileStreak = Date().timeIntervalSince(lastReconcileEnd) < 2.0 ? min(reconcileStreak+1,4) : 0
        if dirty.count>512{dirty=Set(roots.map{$0.path})}
        scheduleReconcile()
    }
    private func scheduleReconcile(){
        guard !paused else{emit("已暂停，结果可能过期");return};scheduled?.cancel()
        let delays=[0.15,0.3,0.6,1.2,1.5];let delay=delays[min(reconcileStreak,4)]
        let work=DispatchWorkItem{[weak self] in self?.reconcileDirty()};scheduled=work;queue.asyncAfter(deadline:.now()+delay,execute:work)
    }
    private func reconcileDirty(){
        guard !paused, !dirty.isEmpty else { return }
        var minimal = [String]()
        for path in dirty.sorted(by: { $0.count < $1.count }) where !minimal.contains(where: { containsPath($0, path) }) {
            minimal.append(path)
        }
        updateIndex(paths: minimal)
    }
    private func scan(_ path: String, rootIndex: Int, store: IndexStore, event: UInt64) throws -> Bool {
        let root = roots[rootIndex]
        let target = root.needsSelection ? root.path : path
        let result = scanDirectory(target, root: root, excluded: [directory.path])
        let scope = result.scope ?? target
        roots[rootIndex].needsSelection = result.rootUnavailable
        failed.removeAll { containsPath(scope, $0.path) }
        for gapPath in result.failures {
            failed.append(AccessGap(path: gapPath, reason: classifyGap(gapPath, result.gapKinds[gapPath] ?? "other")))
        }
        // Repeated events for the same folder must never inflate the gap count.
        var seen=Set<AccessGap>();failed=failed.filter{seen.insert($0).inserted}
        if result.rootUnavailable && !root.needsSelection { emit("部分位置不可访问") }
        return try store.reconcile(scope, root: root, result: result, event: event)
    }
    private func rescanAll() { updateIndex(paths: nil) }

    private func updateIndex(paths: [String]?) {
        guard let store, !stopping else { return }
        let positions = paths?.count ?? roots.count
        emit(trf("正在更新文件位置…（%d 个位置）", positions))
        do {
            // Certify exactly the rows reconciled here. Another instance (including
            // an older version) must not change SQLite between scanning and publication.
            let published: SearchSnapshot = try store.withWriteTransaction {
                let previous = UInt64(store.meta("event_id") ?? "0") ?? 0
                let generation = store.generation
                var changed = false
                if let paths, snapshot?.generation == generation,
                   store.meta("verified_scope_generation") == scopeStamp(generation) {
                    for path in paths {
                        for i in roots.indices {
                            let rootPath = roots[i].path
                            if containsPath(rootPath, path) { changed = try scan(path, rootIndex: i, store: store, event: previous) || changed }
                            else if containsPath(path, rootPath) { changed = try scan(rootPath, rootIndex: i, store: store, event: previous) || changed }
                        }
                    }
                } else {
                    try loadRoots(store)
                    for i in roots.indices { changed = try scan(roots[i].path, rootIndex: i, store: store, event: previous) || changed }
                    try store.setMeta("baseline_complete", "1")
                }
                try store.setMeta("event_id", String(latest))
                // Reuse the current snapshot when nothing changed. This avoids a
                // full-table scan plus a ~60 MB atomic rewrite for every event.
                let next: SearchSnapshot
                if changed || snapshot == nil {
                    try store.setMeta("generation", String(generation+1))
                    next = try store.writeSnapshot()
                } else {
                    next = snapshot!
                }
                try store.setMeta("verified_scope_generation", scopeStamp(next.generation))
                return next
            }
            snapshot = published
            dirty.removeAll()
            lastReconcileEnd = Date()
            changedBatches += 1
            if changedBatches % 20 == 0 { store.incrementalVacuum() }
            emit(failed.isEmpty ? "范围已核对" : "部分位置不可访问")
        } catch { emit("更新未完成：\(error)") }
    }
    func refresh(){queue.async{[self] in rescanAll()}}
    func setPaused(_ value:Bool){queue.async{[self] in paused=value;if value{scheduled?.cancel();emit("已暂停，结果可能过期")}else{if dirty.isEmpty{dirty=Set(roots.map{$0.path})};scheduleReconcile()}}}
    func addRoot(_ url: URL, confirming rootID: UInt32? = nil) {
        let selection = Result { try approvedSelection(url, excluding: directory) }
        queue.async { [self] in
            do {
                let (path, identity) = try selection.get()
                guard let store else { throw SearchFailure.message("无法打开本地索引。") }
                if let rootID, !roots.contains(where: { $0.id == rootID && $0.path == path }) {
                    throw SearchFailure.message("请选择提示中的原目录。要添加其他目录，请使用“添加目录”。")
                }
                if let existing = roots.first(where: { $0.path == path }) {
                    if existing.identity == identity && !existing.needsSelection { emit("该目录已包含在现有范围中。"); return }
                    try store.addRoot(path, sample: existing.sample, identity: identity)
                } else {
                    if roots.contains(where: { !$0.needsSelection && ($0.identity == identity || path.hasPrefix($0.path == "/" ? "/" : $0.path + "/")) }) {
                        emit("该目录已包含在现有范围中。"); return
                    }
                    try store.addRoot(path, sample: false, identity: identity)
                }
                try loadRoots(store)
                snapshot = nil
                latest = FSEventsGetCurrentEventId()
                _ = startStream(since: latest)
                rescanAll()
            } catch { emit("添加目录失败：\(error)") }
        }
    }
    func removeRoot(_ id:UInt32){queue.async{[self] in do{guard let store else{return};try store.removeRoot(id);try loadRoots(store);snapshot=nil;_ = startStream(since:latest);rescanAll()}catch{emit("移除目录失败：\(error)")}}}
    func shutdown(_ completion:@escaping()->Void){queue.async{[self] in
        stopping=true;scheduled?.cancel();stopStream();store=nil
        // AppKit may run a nested termination loop inside a main-queue callback.
        // Reply on the main run loop so the serial main queue cannot block its own reply.
        RunLoop.main.perform(inModes:[.common]){completion()}
    }}
}
