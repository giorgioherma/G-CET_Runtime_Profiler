param([Parameter(Mandatory=$true)][string]$SourceRoot)
$ErrorActionPreference = 'Stop'

$path = Join-Path $SourceRoot 'src\lj_gc.c'
if (!(Test-Path -LiteralPath $path)) { throw "LuaJIT collector missing: $path" }
$src = [IO.File]::ReadAllText($path)
if ($src.Contains('GCET_COLLECTOR_PROBE_V1')) { return }

function Change-Once([string]$src, [string]$anchor, [string]$replacement, [string]$label) {
    $n = ([regex]::Matches($src, [regex]::Escape($anchor))).Count
    if ($n -ne 1) { throw "LuaJIT collector source changed: $label matched $n times" }
    return $src.Replace($anchor, $replacement)
}

$probe = @'
/* GCET_COLLECTOR_PROBE_V1: private LuaJIT static-library readout.
 * Collect and aggregate native collector execution durations, without forcing,
 * changing or advancing garbage collection or invoking the host profiler.
 * Disabled outside explicit capture. No Lua allocations or logger calls.
 * Slow-step retention grows in process-heap chunks only when needed. */
/* GCET_COLLECTOR_PROBE_V2: phase + allocation evidence, capture-only. */
#include <windows.h>
#include <string.h>
#include <limits.h>

typedef struct GCETGCStats {
  unsigned long long stepCalls, stepTicks, maxStepTicks, completedCycles;
  unsigned long long fullCalls, fullTicks, maxFullTicks, frequency;
} GCETGCStats;

static volatile LONG gcet_gc_on = 0;
static volatile LONG64 gcet_gc_step_count = 0, gcet_gc_step_ticks = 0;
static volatile LONG64 gcet_gc_step_max = 0, gcet_gc_completed = 0;
static volatile LONG64 gcet_gc_full_count = 0, gcet_gc_full_ticks = 0;
static volatile LONG64 gcet_gc_full_max = 0;


/* Numeric states from lj_gc.h: pause, propagate, atomic, string sweep, sweep, finalize. */
typedef struct GCETGCSlowEvent {
  unsigned long long startNs, endNs, threadId, registrationId;
  unsigned long long heapBefore, heapAfter, threshold, debt;
  unsigned int phaseBefore, phaseAfter, pause, stepmul;
} GCETGCSlowEvent;
typedef struct GCETGCPhaseStats {
  unsigned long long calls[6], ticks[6];
} GCETGCPhaseStats;
/* The former capacity is now the preallocated first chunk, not a row limit.
 * Only qualifying slow events take the lock; no allocation on ordinary GC steps.
 * Additional storage uses the process heap, never the profiled Lua allocator. */
#define GCET_SLOW_CHUNK_ROWS 2048
typedef struct GCETGCSlowChunk {
  struct GCETGCSlowChunk *next;
  int used;
  GCETGCSlowEvent rows[GCET_SLOW_CHUNK_ROWS];
} GCETGCSlowChunk;
static SRWLOCK gcet_slow_lock = SRWLOCK_INIT;
static GCETGCSlowChunk gcet_slow_first;
static GCETGCSlowChunk *gcet_slow_tail = &gcet_slow_first;
static int gcet_slow_count = 0, gcet_slow_dropped = 0;

static void gcet_gc_slow_append(const GCETGCSlowEvent *event)
{
  AcquireSRWLockExclusive(&gcet_slow_lock);
  /* Capture admission remains at gc_onestep entry. */
  {
    GCETGCSlowChunk *tail = gcet_slow_tail;
    if (tail->used == GCET_SLOW_CHUNK_ROWS) {
      GCETGCSlowChunk *next = (GCETGCSlowChunk*)HeapAlloc(
        GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(GCETGCSlowChunk));
      if (next) {
        tail->next = next;
        gcet_slow_tail = tail = next;
      }
    }
    /* Preserve true allocation failure/representability diagnostics only. */
    if (tail->used < GCET_SLOW_CHUNK_ROWS && gcet_slow_count < INT_MAX) {
      tail->rows[tail->used++] = *event;
      ++gcet_slow_count;
    } else if (gcet_slow_dropped < INT_MAX) {
      ++gcet_slow_dropped;
    }
  }
  ReleaseSRWLockExclusive(&gcet_slow_lock);
}

static void gcet_gc_slow_reset(void)
{
  GCETGCSlowChunk *chunk;
  AcquireSRWLockExclusive(&gcet_slow_lock);
  chunk = gcet_slow_first.next;
  while (chunk) {
    GCETGCSlowChunk *next = chunk->next;
    HeapFree(GetProcessHeap(), 0, chunk);
    chunk = next;
  }
  gcet_slow_first.next = NULL;
  gcet_slow_first.used = 0;
  gcet_slow_tail = &gcet_slow_first;
  gcet_slow_count = gcet_slow_dropped = 0;
  ReleaseSRWLockExclusive(&gcet_slow_lock);
}
static volatile LONG64 gcet_phase_calls[6], gcet_phase_ticks[6];
static volatile LONG64 gcet_segment_ticks = 0, gcet_segment_offset_ns = 0, gcet_frequency = 0;
static __declspec(thread) unsigned long long gcet_current_registration = 0;
static __declspec(thread) unsigned long long gcet_gross_alloc_bytes = 0;

/* VM-state context for unattributed allocation, NOT mod ownership.
 * Capture only, no Lua stack walk or new Lua calls. 1200 seconds + overflow. */
#define GGC_UNSCOPED_STATES 8
#define GGC_UNSCOPED_SECONDS 1200
typedef struct GGCUnscopedContext { unsigned long long bytes, operations; } GGCUnscopedContext;
typedef struct GGCUnscopedSecond { GGCUnscopedContext states[GGC_UNSCOPED_STATES]; } GGCUnscopedSecond;
static GGCUnscopedContext ggc_unscoped_contexts[GGC_UNSCOPED_STATES];
static GGCUnscopedSecond ggc_unscoped_seconds[GGC_UNSCOPED_SECONDS+1];
static volatile LONG64 gcet_segment_wall_ms = 0;
static unsigned int ggc_unscoped_vmstate(const global_State *g) {
  unsigned int state = g ? ~(unsigned int)g->vmstate : GGC_UNSCOPED_STATES-1;
  return state < GGC_UNSCOPED_STATES-1 ? state : GGC_UNSCOPED_STATES-1;
}
void ggc_trace_unscoped_context_read(GGCUnscopedContext *out, int capacity) {
  int i;
  if (!out || capacity <= 0) return;
  for (i=0; i<capacity && i<GGC_UNSCOPED_STATES; i++) out[i]=ggc_unscoped_contexts[i];
}
int ggc_trace_unscoped_seconds_read(GGCUnscopedSecond *out, int capacity) {
  int i, count=GGC_UNSCOPED_SECONDS+1;
  if (!out || capacity <= 0) return 0;
  if (count > capacity) count=capacity;
  for (i=0; i<count; i++) out[i]=ggc_unscoped_seconds[i];
  return count;
}

/* Allocation morphology + native execution boundary evidence.
 * These are context tags, NEVER proof of a Lua source/mod producer.
 * Exactly measured owner-0 positive growth, capture-only and bounded.
 * Native stack snapshots are sampled, not extrapolated. */
#define GGC_ORIGIN_KINDS 2
#define GGC_SIZE_TIERS 6
#define GGC_BRIDGE_KINDS 9
/* Four fixed native snapshots per capture-second bin, 1200s + overflow.
 * This bounds stack walking and covers the whole capture instead of
 * exhausting a global prefix-only buffer after ~300 seconds. */
#define GGC_NATIVE_PER_SECOND 4
#define GGC_NATIVE_SAMPLES (GGC_NATIVE_PER_SECOND*(GGC_UNSCOPED_SECONDS+1))
typedef struct GGCUnscopedDimension { unsigned long long bytes, operations; } GGCUnscopedDimension;
typedef struct GGCUnscopedDetail {
  GGCUnscopedDimension morphology[GGC_ORIGIN_KINDS][GGC_SIZE_TIERS];
  /* Both arrays independently reconcile to RESIZE_GROWTH positive growth. */
  GGCUnscopedDimension reallocDeltas[2][GGC_SIZE_TIERS];
  GGCUnscopedDimension reallocNewSizes[2][GGC_SIZE_TIERS];
  GGCUnscopedDimension bridges[GGC_BRIDGE_KINDS];
} GGCUnscopedDetail;
typedef struct GGCUnscopedPathSecond {
  GGCUnscopedDimension paths[GGC_ORIGIN_KINDS];
  GGCUnscopedDimension reallocOrigins[2];
  GGCUnscopedDimension bridges[GGC_BRIDGE_KINDS];
} GGCUnscopedPathSecond;
typedef struct GGCUnscopedNativeSample {
  unsigned long long captureMs, positiveBytes, operationSequence;
  unsigned int vmState, allocatorPath, bridgeContext, depth, reallocOrigin;
  unsigned long long oldSize, newSize, methodHash, classHash;
  void *frames[6];
} GGCUnscopedNativeSample;
static GGCUnscopedDetail ggc_unscoped_detail;
static GGCUnscopedPathSecond ggc_unscoped_path_seconds[GGC_UNSCOPED_SECONDS+1];
static GGCUnscopedNativeSample ggc_unscoped_samples[GGC_NATIVE_SAMPLES];
static volatile LONG ggc_unscoped_sample_seen=0;
static volatile LONG ggc_unscoped_sample_second_seen[GGC_UNSCOPED_SECONDS+1];
static volatile LONG64 ggc_unscoped_sample_dropped=0;
static unsigned long long ggc_unscoped_sequence=0;
static __declspec(thread) unsigned int ggc_bridge_context=0;
static __declspec(thread) unsigned long long ggc_method_hash=0;
static __declspec(thread) unsigned long long gcet_unscoped_thread_bytes=0;
static __declspec(thread) unsigned long long gcet_unscoped_thread_ops=0;
unsigned long long gcet_gc_unscoped_thread_bytes(void) { return gcet_unscoped_thread_bytes; }
unsigned long long gcet_gc_unscoped_thread_ops(void) { return gcet_unscoped_thread_ops; }
static __declspec(thread) unsigned long long ggc_class_hash=0;
/* Capture-only TLS tags. Never dereference native RTTI or Lua objects
 * on the LuaJIT allocator hot path; only copy the already-scoped hashes. */
unsigned long long ggc_trace_method_set(unsigned long long hash) {
  unsigned long long old=ggc_method_hash;
  ggc_method_hash=hash;
  return old;
}
unsigned long long ggc_trace_class_set(unsigned long long hash) {
  unsigned long long old=ggc_class_hash;
  ggc_class_hash=hash;
  return old;
}
unsigned int ggc_trace_bridge_set(unsigned int context) {
  unsigned int old=ggc_bridge_context;
  ggc_bridge_context=context < GGC_BRIDGE_KINDS ? context : 0;
  return old;
}
void ggc_trace_unscoped_detail_read(GGCUnscopedDetail *out) { if(out) *out=ggc_unscoped_detail; }
int ggc_trace_unscoped_path_seconds_read(GGCUnscopedPathSecond *out,int cap) {
  int i,n=GGC_UNSCOPED_SECONDS+1;
  if(!out||cap<=0)return 0;
  if(cap<n)n=cap;
  for(i=0;i<n;i++)out[i]=ggc_unscoped_path_seconds[i];
  return n;
}
int ggc_trace_unscoped_samples_read(GGCUnscopedNativeSample *out,int cap,
                                     unsigned long long *dropped) {
  int i,n=0;
  if(dropped)*dropped=(unsigned long long)InterlockedCompareExchange64(&ggc_unscoped_sample_dropped,0,0);
  if(!out||cap<=0)return 0;
  /* Per-second slots are intentionally sparse. Read actual populated slots
   * in capture-time order; never emit zeroed phantom samples. */
  for(i=0;i<GGC_NATIVE_SAMPLES && n<cap;i++) {
    if(ggc_unscoped_samples[i].operationSequence!=0)
      out[n++]=ggc_unscoped_samples[i];
  }
  return n;
}
static unsigned int ggc_size_tier(unsigned long long bytes) {
  if(bytes<64)return 0;
  if(bytes<256)return 1;
  if(bytes<1024)return 2;
  if(bytes<4096)return 3;
  if(bytes<16384)return 4;
  return 5;
}
static void ggc_unscoped_extended(unsigned long long bytes,unsigned int path,
                                  unsigned int state,unsigned long long second,
                                  unsigned long long captureMs,
                                  unsigned long long oldSize,unsigned long long newSize) {
  unsigned int tier=ggc_size_tier(bytes), bridge=ggc_bridge_context;
  unsigned int origin = path == 0 ? (oldSize == 0 ? 0 : 1) : 2;
  unsigned long long seq=++ggc_unscoped_sequence;
  GGCUnscopedDimension *shape=&ggc_unscoped_detail.morphology[path][tier];
  GGCUnscopedDimension *scope=&ggc_unscoped_detail.bridges[bridge];
  GGCUnscopedPathSecond *bin=&ggc_unscoped_path_seconds[(unsigned int)second];
  shape->bytes+=bytes;shape->operations++;
  scope->bytes+=bytes;scope->operations++;
  bin->paths[path].bytes+=bytes;bin->paths[path].operations++;
  if(path==0) {
    GGCUnscopedDimension *delta=&ggc_unscoped_detail.reallocDeltas[origin][tier];
    GGCUnscopedDimension *absolute=&ggc_unscoped_detail.reallocNewSizes[origin][ggc_size_tier(newSize)];
    GGCUnscopedDimension *bySecond=&bin->reallocOrigins[origin];
    delta->bytes+=bytes;delta->operations++;
    absolute->bytes+=bytes;absolute->operations++;
    bySecond->bytes+=bytes;bySecond->operations++;
  }
  bin->bridges[bridge].bytes+=bytes;bin->bridges[bridge].operations++;
  /* Fixed-stride native callpath snapshots; never unwind every allocation. */
  if((seq & 1023ULL)==0 || (bytes>=16384 && (seq & 127ULL)==0)) {
    LONG slot=InterlockedIncrement(&ggc_unscoped_sample_second_seen[(unsigned int)second])-1;
    if(slot>=0 && slot<GGC_NATIVE_PER_SECOND) {
      unsigned int idx=(unsigned int)second*GGC_NATIVE_PER_SECOND+(unsigned int)slot;
      GGCUnscopedNativeSample *s=&ggc_unscoped_samples[idx];
      s->captureMs=captureMs; s->positiveBytes=bytes;
      s->operationSequence=seq;s->vmState=state;
      s->allocatorPath=path;s->bridgeContext=bridge;
      s->reallocOrigin=origin;s->oldSize=oldSize;s->newSize=newSize;
      s->methodHash=ggc_method_hash;s->classHash=ggc_class_hash;
      s->depth=(unsigned int)CaptureStackBackTrace(2,6,s->frames,NULL);
      InterlockedIncrement(&ggc_unscoped_sample_seen);
    } else { InterlockedIncrement64(&ggc_unscoped_sample_dropped); }
  }
}

static void ggc_unscoped_observe(const global_State *g, unsigned long long bytes, unsigned int path,
                                  unsigned long long oldSize,unsigned long long newSize) {
  unsigned int vmstate=ggc_unscoped_vmstate(g);
  unsigned long long nowMs=(unsigned long long)GetTickCount64();
  unsigned long long startMs=(unsigned long long)InterlockedCompareExchange64(&gcet_segment_wall_ms,0,0);
  unsigned long long offsetNs=(unsigned long long)InterlockedCompareExchange64(&gcet_segment_offset_ns,0,0);
  unsigned long long second=offsetNs/1000000000ULL +
    (nowMs >= startMs ? (nowMs-startMs)/1000ULL : 0);
  GGCUnscopedContext *tot, *bin;
  if (second > GGC_UNSCOPED_SECONDS) second=GGC_UNSCOPED_SECONDS;
  tot=&ggc_unscoped_contexts[vmstate];
  bin=&ggc_unscoped_seconds[(unsigned int)second].states[vmstate];
  tot->bytes+=bytes; tot->operations++;
  bin->bytes+=bytes; bin->operations++;
  ggc_unscoped_extended(bytes,path,vmstate,second,offsetNs/1000000ULL+(nowMs>=startMs?nowMs-startMs:0),oldSize,newSize);
}


/* G-GC Tracer: capture-gated, allocation-free native counters and sampled
 * lifetime side table. No object header changes and no collector decisions. */
#define GGC_OWNER_CAP 32768
#define GGC_SAMPLE_CAP 65536
typedef struct GGCTraceOwner {
  unsigned long long bytes, allocations, objects, strings;
  unsigned long long samples, collisions, freedSamples, freedBytes;
  unsigned long long lifetimeTicks, finalizedSamples;
  unsigned long long freedTables, freedStrings, freedUserdata, freedCdata, freedOther;
} GGCTraceOwner;
typedef struct GGCSample {
  void *p;
  unsigned long long owner, bytes, born;
} GGCSample;
static GGCTraceOwner ggc_owners[GGC_OWNER_CAP];
/* Bounded exact allocation partitions for the currently executing callback.
 * Registration zero (pre-dispatch/shared marshalling) remains unowned. */
typedef struct GGCRegisteredPressure {
  unsigned long long reallocBytes, reallocOps, newObjectBytes, newObjectOps;
  GGCUnscopedDimension bridges[GGC_BRIDGE_KINDS];
} GGCRegisteredPressure;
static GGCRegisteredPressure ggc_registered_pressure[GGC_OWNER_CAP];
void ggc_registered_pressure_read(unsigned long long id, GGCRegisteredPressure *out) {
  if(out) *out=ggc_registered_pressure[id < GGC_OWNER_CAP-1 ?
    (unsigned int)id : GGC_OWNER_CAP-1];
}
static GGCSample ggc_samples[GGC_SAMPLE_CAP];
static volatile LONG ggc_focus[GGC_OWNER_CAP];
static __declspec(thread) unsigned long long ggc_alloc_ops = 0;
static volatile LONG64 ggc_sequence = 0, ggc_finalizer_calls = 0;
static unsigned int ggc_owner(void) {
  return gcet_current_registration < GGC_OWNER_CAP - 1
    ? (unsigned int)gcet_current_registration : GGC_OWNER_CAP - 1;
}
unsigned long long gcet_gc_alloc_ops(void) { return ggc_alloc_ops; }
void ggc_trace_focus_set(unsigned long long id, int yes) {
  if (id > 0 && id < GGC_OWNER_CAP - 1)
    InterlockedExchange(&ggc_focus[(unsigned int)id], yes ? 1 : 0);
}
int ggc_trace_focused(unsigned long long id) {
  return id > 0 && id < GGC_OWNER_CAP - 1 &&
    InterlockedCompareExchange(&ggc_focus[(unsigned int)id],0,0) != 0;
}
void ggc_trace_owner_read(unsigned long long id, GGCTraceOwner *out) {
  if (out) *out = ggc_owners[id < GGC_OWNER_CAP - 1 ? (unsigned int)id : GGC_OWNER_CAP - 1];
}
unsigned long long ggc_trace_finalizer_calls(void) {
  return (unsigned long long)InterlockedCompareExchange64(&ggc_finalizer_calls,0,0);
}
void ggc_trace_object_created(void *object, unsigned long long bytes, unsigned int string) {
  unsigned int owner, slot;
  unsigned long long sequence;
  LARGE_INTEGER now;
  GGCSample *tag;
  if (InterlockedCompareExchange(&gcet_gc_on,0,0) == 0 || !object) return;
  owner = ggc_owner();
  ggc_owners[owner].objects++;
  if (string) ggc_owners[owner].strings++;
  sequence = (unsigned long long)InterlockedIncrement64(&ggc_sequence);
  if (sequence % (InterlockedCompareExchange(&ggc_focus[owner],0,0) ? 32 : 512)) return;
  slot = (unsigned int)((((uintptr_t)object >> 4) ^ ((uintptr_t)object >> 17)) & (GGC_SAMPLE_CAP-1));
  tag = &ggc_samples[slot];
  if (tag->p) { ggc_owners[owner].collisions++; return; }
  QueryPerformanceCounter(&now);
  tag->owner = owner;
  tag->bytes = bytes;
  tag->born = (unsigned long long)now.QuadPart;
  tag->p = object;
  ggc_owners[owner].samples++;
}
void ggc_trace_object_freed(GCobj *object) {
  unsigned int slot, type;
  GGCSample *tag;
  GGCTraceOwner *owner;
  LARGE_INTEGER now;
  if (InterlockedCompareExchange(&gcet_gc_on,0,0) == 0 || !object) return;
#if LJ_HASFFI
  /* Finalizable cdata first moves to mmudata; memory is NOT freed yet. */
  if (object->gch.gct == ~LJ_TCDATA &&
      (gco2cd(object)->marked & LJ_GC_CDATA_FIN)) return;
#endif
  slot = (unsigned int)((((uintptr_t)object >> 4) ^ ((uintptr_t)object >> 17)) & (GGC_SAMPLE_CAP-1));
  tag = &ggc_samples[slot];
  if (tag->p != object) return;
  owner = &ggc_owners[(unsigned int)tag->owner];
  owner->freedSamples++;
  owner->freedBytes += tag->bytes;
  QueryPerformanceCounter(&now);
  if ((unsigned long long)now.QuadPart >= tag->born)
    owner->lifetimeTicks += (unsigned long long)now.QuadPart - tag->born;
  type = (unsigned int)object->gch.gct;
  if (type == (unsigned int)~LJ_TTAB) owner->freedTables++;
  else if (type == (unsigned int)~LJ_TSTR) owner->freedStrings++;
  else if (type == (unsigned int)~LJ_TUDATA) owner->freedUserdata++;
#if LJ_HASFFI
  else if (type == (unsigned int)~LJ_TCDATA) owner->freedCdata++;
#endif
  else owner->freedOther++;
  tag->p = NULL;
}
static void ggc_trace_object_finalized(GCobj *object) {
  unsigned int slot;
  if (InterlockedCompareExchange(&gcet_gc_on,0,0) == 0 || !object) return;
  InterlockedIncrement64(&ggc_finalizer_calls);
  slot = (unsigned int)((((uintptr_t)object >> 4) ^ ((uintptr_t)object >> 17)) & (GGC_SAMPLE_CAP-1));
  if (ggc_samples[slot].p == object)
    ggc_owners[(unsigned int)ggc_samples[slot].owner].finalizedSamples++;
}


unsigned long long gcet_gc_scope_set(unsigned long long registration)
{
  unsigned long long old = gcet_current_registration;
  gcet_current_registration = registration;
  return old;
}
unsigned long long gcet_gc_alloc_bytes(void) { return gcet_gross_alloc_bytes; }
static void gcet_gc_alloc_observe(const global_State *g, unsigned long long oldSize, unsigned long long newSize, unsigned int allocationPath)
{
  if (newSize > oldSize && InterlockedCompareExchange(&gcet_gc_on, 0, 0) != 0)
  {
    unsigned int owner = ggc_owner();
    gcet_gross_alloc_bytes += newSize - oldSize;
    ggc_alloc_ops++;
    ggc_owners[owner].bytes += newSize - oldSize;
    ggc_owners[owner].allocations++;
    if (owner == 0) {
      gcet_unscoped_thread_bytes += newSize - oldSize;
      ++gcet_unscoped_thread_ops;
      /* Shared marshalling precedes per-subscriber delivery. */
      ggc_unscoped_observe(g, newSize - oldSize, allocationPath, oldSize, newSize);
    } else {
      GGCRegisteredPressure *p=&ggc_registered_pressure[owner];
      unsigned long long growth=newSize-oldSize;
      unsigned int bridge=ggc_bridge_context < GGC_BRIDGE_KINDS ?
        ggc_bridge_context : 0;
      if (allocationPath==0) { p->reallocBytes+=growth; p->reallocOps++; }
      else { p->newObjectBytes+=growth; p->newObjectOps++; }
      p->bridges[bridge].bytes+=growth;
      p->bridges[bridge].operations++;
    }
  }
}
void gcet_gc_trace_segment(unsigned long long captureOffsetNs)
{
  LARGE_INTEGER tick, freq;
  QueryPerformanceCounter(&tick);
  QueryPerformanceFrequency(&freq);
  InterlockedExchange64(&gcet_segment_wall_ms, (LONG64)GetTickCount64());
  InterlockedExchange64(&gcet_segment_ticks, tick.QuadPart);
  InterlockedExchange64(&gcet_frequency, freq.QuadPart);
  InterlockedExchange64(&gcet_segment_offset_ns, (LONG64)captureOffsetNs);
}
static unsigned long long gcet_gc_capture_ns(LONG64 ticks)
{
  LONG64 base = InterlockedCompareExchange64(&gcet_segment_ticks, 0, 0);
  LONG64 freq = InterlockedCompareExchange64(&gcet_frequency, 0, 0);
  unsigned long long offset = (unsigned long long)InterlockedCompareExchange64(&gcet_segment_offset_ns, 0, 0);
  if (freq <= 0 || ticks < base) return offset;
  return offset + (unsigned long long)((double)(ticks - base) * (1000000000.0 / (double)freq));
}
int gcet_gc_slow_read(GCETGCSlowEvent *out, int capacity, int *dropped)
{
  int copied = 0;
  GCETGCSlowChunk *chunk;
  AcquireSRWLockShared(&gcet_slow_lock);
  if (dropped) *dropped = gcet_slow_dropped;
  if (!out || capacity <= 0) {
    /* Size query for the stopped capture: the caller allocates the exact export. */
    copied = gcet_slow_count;
  } else {
    for (chunk = &gcet_slow_first; chunk && copied < capacity; chunk = chunk->next) {
      int n = chunk->used;
      if (n > capacity - copied) n = capacity - copied;
      memcpy(out + copied, chunk->rows, (size_t)n * sizeof(GCETGCSlowEvent));
      copied += n;
    }
  }
  ReleaseSRWLockShared(&gcet_slow_lock);
  return copied;
}
void gcet_gc_phase_read(GCETGCPhaseStats *out)
{
  int i;
  if (!out) return;
  for (i = 0; i < 6; i++) {
    out->calls[i] = (unsigned long long)InterlockedCompareExchange64(&gcet_phase_calls[i], 0, 0);
    out->ticks[i] = (unsigned long long)InterlockedCompareExchange64(&gcet_phase_ticks[i], 0, 0);
  }
}

static void gcet_gc_atomic_max(volatile LONG64 *target, LONG64 duration)
{
  LONG64 old = InterlockedCompareExchange64(target, 0, 0);
  while (old < duration) {
    LONG64 observed = InterlockedCompareExchange64(target, duration, old);
    if (observed == old) return;
    old = observed;
  }
}

void gcet_gc_stats_set(int enable, int reset)
{
  InterlockedExchange(&gcet_gc_on, 0);
  if (reset) {
    int i;
    memset(ggc_owners, 0, sizeof(ggc_owners));
    memset(ggc_registered_pressure, 0, sizeof(ggc_registered_pressure));
    memset(ggc_unscoped_contexts, 0, sizeof(ggc_unscoped_contexts));
    memset(ggc_unscoped_seconds, 0, sizeof(ggc_unscoped_seconds));
    memset(&ggc_unscoped_detail, 0, sizeof(ggc_unscoped_detail));
    memset(ggc_unscoped_path_seconds, 0, sizeof(ggc_unscoped_path_seconds));
    memset(ggc_unscoped_samples, 0, sizeof(ggc_unscoped_samples));
    memset((void*)ggc_unscoped_sample_second_seen, 0, sizeof(ggc_unscoped_sample_second_seen));
    InterlockedExchange(&ggc_unscoped_sample_seen, 0);
    InterlockedExchange64(&ggc_unscoped_sample_dropped, 0);
    ggc_unscoped_sequence = 0;
    memset(ggc_focus, 0, sizeof(ggc_focus));
    memset(ggc_samples, 0, sizeof(ggc_samples));
    InterlockedExchange64(&ggc_sequence, 0);
    InterlockedExchange64(&ggc_finalizer_calls, 0);
    gcet_gc_slow_reset();
    for (i = 0; i < 6; i++) {
      InterlockedExchange64(&gcet_phase_calls[i], 0);
      InterlockedExchange64(&gcet_phase_ticks[i], 0);
    }
    InterlockedExchange64(&gcet_gc_step_count, 0);
    InterlockedExchange64(&gcet_gc_step_ticks, 0);
    InterlockedExchange64(&gcet_gc_step_max, 0);
    InterlockedExchange64(&gcet_gc_completed, 0);
    InterlockedExchange64(&gcet_gc_full_count, 0);
    InterlockedExchange64(&gcet_gc_full_ticks, 0);
    InterlockedExchange64(&gcet_gc_full_max, 0);
  }
  if (!enable && !reset) memset(ggc_samples, 0, sizeof(ggc_samples));
  if (enable) InterlockedExchange(&gcet_gc_on, 1);
}

void gcet_gc_stats_read(GCETGCStats *out)
{
  LARGE_INTEGER freq;
  if (!out) return;
  out->stepCalls = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_step_count, 0, 0);
  out->stepTicks = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_step_ticks, 0, 0);
  out->maxStepTicks = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_step_max, 0, 0);
  out->completedCycles = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_completed, 0, 0);
  out->fullCalls = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_full_count, 0, 0);
  out->fullTicks = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_full_ticks, 0, 0);
  out->maxFullTicks = (unsigned long long)InterlockedCompareExchange64(&gcet_gc_full_max, 0, 0);
  out->frequency = QueryPerformanceFrequency(&freq) && freq.QuadPart > 0
      ? (unsigned long long)freq.QuadPart : 0;
}

'@
$src = Change-Once $src '#include "lj_vm.h"' ('#include "lj_vm.h"' + [Environment]::NewLine + $probe) 'GC definitions after all LuaJIT headers'
$src = Change-Once $src 'int LJ_FASTCALL lj_gc_step(lua_State *L)' 'static int LJ_FASTCALL gcet_original_gc_step(lua_State *L)' 'GC step function'

$step = @'
int LJ_FASTCALL lj_gc_step(lua_State *L)
{
  LARGE_INTEGER begin, end;
  LONG64 ticks;
  int result;
  if (InterlockedCompareExchange(&gcet_gc_on, 0, 0) == 0)
    return gcet_original_gc_step(L);
  QueryPerformanceCounter(&begin);
  result = gcet_original_gc_step(L);
  QueryPerformanceCounter(&end);
  ticks = end.QuadPart - begin.QuadPart;
  if (ticks < 0) ticks = 0;
  InterlockedIncrement64(&gcet_gc_step_count);
  InterlockedAdd64(&gcet_gc_step_ticks, ticks);
  gcet_gc_atomic_max(&gcet_gc_step_max, ticks);
  if (result == 1) InterlockedIncrement64(&gcet_gc_completed);
  return result;
}

'@
$src = Change-Once $src 'static size_t gc_onestep(lua_State *L)' 'static size_t gcet_original_onestep(lua_State *L)' 'GC state operation'
$phase = @'

/* Time each indivisible internal GC operation. Values are wall-clock
 * intervals, potentially including OS thread descheduling. No GC calls added. */
static size_t gc_onestep(lua_State *L)
{
  global_State *g = G(L);
  unsigned int phase;
  unsigned long long before, threshold, debt;
  LARGE_INTEGER start, end;
  LONG64 ticks, freq;
  size_t cost;
  if (InterlockedCompareExchange(&gcet_gc_on, 0, 0) == 0)
    return gcet_original_onestep(L);
  phase = (unsigned int)g->gc.state;
  before = (unsigned long long)g->gc.total;
  threshold = (unsigned long long)g->gc.threshold;
  debt = (unsigned long long)g->gc.debt;
  QueryPerformanceCounter(&start);
  cost = gcet_original_onestep(L);
  QueryPerformanceCounter(&end);
  ticks = end.QuadPart - start.QuadPart;
  if (ticks < 0) ticks = 0;
  if (phase < 6) {
    InterlockedIncrement64(&gcet_phase_calls[phase]);
    InterlockedAdd64(&gcet_phase_ticks[phase], ticks);
  }
  freq = InterlockedCompareExchange64(&gcet_frequency, 0, 0);
  if (freq > 0 && ticks >= freq / 500) {
    GCETGCSlowEvent e;
    e.startNs = gcet_gc_capture_ns(start.QuadPart);
    e.endNs = gcet_gc_capture_ns(end.QuadPart);
    e.threadId = (unsigned long long)GetCurrentThreadId();
    e.registrationId = gcet_current_registration;
    e.heapBefore = before;
    e.heapAfter = (unsigned long long)g->gc.total;
    e.threshold = threshold;
    e.debt = debt;
    e.phaseBefore = phase;
    e.phaseAfter = (unsigned int)g->gc.state;
    e.pause = (unsigned int)g->gc.pause;
    e.stepmul = (unsigned int)g->gc.stepmul;
    gcet_gc_slow_append(&e);
  }
  return cost;
}

'@
$src = Change-Once $src '/* Perform a limited amount of incremental GC steps. */' ($phase + '/* Perform a limited amount of incremental GC steps. */') 'internal collector phase wrapper'
$src = Change-Once $src '  g->gc.total = (g->gc.total - osz) + nsz;' ('  gcet_gc_alloc_observe(g, osz, nsz, 0);' + [Environment]::NewLine + '  g->gc.total = (g->gc.total - osz) + nsz;') 'realloc accounting'
$src = Change-Once $src '  g->gc.total += size;' ('  gcet_gc_alloc_observe(g, 0, size, 1);' + [Environment]::NewLine + '  ggc_trace_object_created(o, size, 0);' + [Environment]::NewLine + '  g->gc.total += size;') 'new GC object accounting'

$src = Change-Once $src '      gc_freefunc[o->gch.gct - ~LJ_TSTR](g, o);' ('      ggc_trace_object_freed(o);' + [Environment]::NewLine + '      gc_freefunc[o->gch.gct - ~LJ_TSTR](g, o);') 'object sweep'
$src = Change-Once $src '      lj_str_free(g, gco2str(o));' ('      ggc_trace_object_freed(o);' + [Environment]::NewLine + '      lj_str_free(g, gco2str(o));') 'string sweep'
$src = Change-Once $src '  uint8_t oldh = hook_save(g);' ('  ggc_trace_object_finalized(o);' + [Environment]::NewLine + '  uint8_t oldh = hook_save(g);') 'executed finalizer callback'

$src = Change-Once $src '/* Ditto, but fix the stack top first. */' ($step + '/* Ditto, but fix the stack top first. */') 'incremental wrapper'
$src = Change-Once $src 'void lj_gc_fullgc(lua_State *L)' 'static void gcet_original_gc_full(lua_State *L)' 'full GC function'

$full = @'
void lj_gc_fullgc(lua_State *L)
{
  LARGE_INTEGER begin, end;
  LONG64 ticks;
  if (InterlockedCompareExchange(&gcet_gc_on, 0, 0) == 0) {
    gcet_original_gc_full(L);
    return;
  }
  QueryPerformanceCounter(&begin);
  gcet_original_gc_full(L);
  QueryPerformanceCounter(&end);
  ticks = end.QuadPart - begin.QuadPart;
  if (ticks < 0) ticks = 0;
  InterlockedIncrement64(&gcet_gc_full_count);
  InterlockedAdd64(&gcet_gc_full_ticks, ticks);
  gcet_gc_atomic_max(&gcet_gc_full_max, ticks);
}

'@
$src = Change-Once $src '/* -- Write barriers ------------------------------------------------------ */' ($full + '/* -- Write barriers ------------------------------------------------------ */') 'full GC wrapper'
[IO.File]::WriteAllText($path, $src, [Text.UTF8Encoding]::new($false))
Write-Host 'GCET collector probe: instrumented pinned LuaJIT source (capture-gated).'

# Interned strings bypass lj_mem_newgco; instrument their creation separately.
$strPath = Join-Path $SourceRoot 'src\lj_str.c'
$strSrc = [IO.File]::ReadAllText($strPath)
$strSrc = Change-Once $strSrc '#include "lj_obj.h"' ('#include "lj_obj.h"' + [Environment]::NewLine + 'void ggc_trace_object_created(void *object, unsigned long long bytes, unsigned int string);' + [Environment]::NewLine + 'void ggc_trace_object_freed(GCobj *object);') 'string hook declaration'
# Newer LuaJIT forks may free dead strings during an optional rehash.
# The pinned 2023 OpenResty revision has no such path; ordinary GC sweep
# remains mandatory and fully instrumented.
if ($strSrc.Contains('  lj_str_free(g, s);')) {
  $strSrc = Change-Once $strSrc '  lj_str_free(g, s);' ('  ggc_trace_object_freed(obj2gco(s));' + [Environment]::NewLine + '  lj_str_free(g, s);') 'optional string rehash free'
}
$strSrc = Change-Once $strSrc '  return s;  /* Return newly interned string. */' ('  ggc_trace_object_created(s, lj_str_size(len), 1);' + [Environment]::NewLine + '  return s;  /* Return newly interned string. */') 'string birth'
[IO.File]::WriteAllText($strPath, $strSrc, [Text.UTF8Encoding]::new($false))

# Aligned or variable-length cdata bypass lj_mem_newgco.
$cdataPath = Join-Path $SourceRoot 'src\lj_cdata.c'
$cdataSrc = [IO.File]::ReadAllText($cdataPath)
$cdataSrc = Change-Once $cdataSrc '#include "lj_cdata.h"' ('#include "lj_cdata.h"' + [Environment]::NewLine + 'void ggc_trace_object_created(void *object, unsigned long long bytes, unsigned int string);') 'variable cdata declaration'
$cdataSrc = Change-Once $cdataSrc '  cd->ctypeid = id;' ('  cd->ctypeid = id;' + [Environment]::NewLine + '  ggc_trace_object_created(cd, (unsigned long long)(extra + sz), 0);') 'variable cdata birth'
[IO.File]::WriteAllText($cdataPath, $cdataSrc, [Text.UTF8Encoding]::new($false))
