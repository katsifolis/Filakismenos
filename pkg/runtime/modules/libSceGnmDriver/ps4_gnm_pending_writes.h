// SPDX-License-Identifier: GPL-2.0-or-later
// PS4Recomp - the guest memory ranges written by GPU work that has not completed, for the
// renderer's hazard checks (OverlapsPendingWrite in ps4_gnm_draw.mm: a sampled texture written
// by pending work is copied behind it on the GPU, or the GPU is drained).
// The renderer used to scan, per check (about 6200 per TLOU frame), the write list of the open
// command buffer and of every command buffer in flight: about 400 records per check on Metal 4,
// whose seqs complete later than Metal 3's. Here each distinct range is kept once, with its latest
// write: the epoch of that write and the seq it was committed in (kOpen while it is in the open
// command buffer). A range is pending while its latest write is (the latest write is the last to
// complete), and the latest epoch among the overlapping pending writes is the latest write's: the
// answers are those of the scan. Most pending ranges are distinct (guest memory granules), so
// a query does not walk them all: the pending entries are also listed per 1 MiB of guest address
// (kBucketShift), with their ranges, and a query looks at the buckets it covers; one covering 65 or
// more buckets (kWideBuckets + 1) walks the pending entries instead, and an entry covering 65 or more
// is in every query's list (wide_).
// The entries of each commit are kept as one list, so a completion visits only the ranges it
// completes, and takes only those from their buckets.
// Completed entries stay for reuse (no allocation in steady state). Not thread-safe (the encoder
// thread's).
// Two command buffers can be open at once (the main one and the asynchronous compute one, kTargets):
// a write belongs to the open command buffer of its target until that one is committed. A range
// written by both while both are open keeps its latest write only (a race between the GNM queues on
// GCN as well); the renderer's per-command-buffer write lists still invalidate at each completion.
#ifndef PS4_GNM_PENDING_WRITES_H
#define PS4_GNM_PENDING_WRITES_H

#include <stdint.h>

#include <algorithm>
#include <vector>

namespace ps4gnm {

class GnmPendingWrites {
public:
    static constexpr uint64_t kOpen = UINT64_MAX; // the seq of a write in an open command buffer
    static constexpr size_t kKeepIdle = 4096;      // the default keep_idle (below)
    static constexpr int kTargets = 2;             // open command buffers: 0 main, 1 asynchronous compute

    struct Range {
        uint64_t addr = 0, size = 0, epoch = 0;
    };
    // keep_idle: completed entries kept for reuse beyond 4x the pending ones (lower in the test, to
    // run Compact)
    explicit GnmPendingWrites(size_t keep_idle = kKeepIdle) : keep_idle_(keep_idle) {}

    // [addr, addr + size) written by target tgt's open command buffer, as write number `epoch`
    // (increasing over all targets). The range does not wrap: it is guest memory.
    void Note(uint64_t addr, uint64_t size, uint64_t epoch, int tgt = 0) {
        if (!size) return;
        const uint32_t i = idx_.FindOrAdd(KeyHash(addr, size), (uint32_t)e_.size(), [&](uint32_t k) {
            return e_[k].addr == addr && e_[k].size == size;
        });
        if (i == e_.size()) e_.push_back({addr, size, 0, 0, kNone, 0}); // not open yet: joins open_ below
        Entry& e = e_[i];
        if (e.seq != kOpen || e.tgt != tgt) open_[tgt].push_back(i);
        e.epoch = epoch;
        e.seq = kOpen;
        e.tgt = (uint8_t)tgt;
        if (e.live == kNone) {
            e.live = (uint32_t)live_.size();
            live_.push_back(i);
            AddToBuckets(i);
        }
    }
    // Target tgt's open command buffer was committed as `seq`.
    void Commit(uint64_t seq, int tgt = 0) {
        std::vector<uint32_t>& open = open_[tgt];
        size_t n = 0;
        for (uint32_t i : open)
            if (e_[i].seq == kOpen && e_[i].tgt == tgt) { // (a later write of another target took it)
                e_[i].seq = seq;
                open[n++] = i;
            }
        open.resize(n);
        if (open.empty()) return;
        flights_.push_back({seq, {}});
        if (!spare_.empty()) {
            flights_.back().entries = std::move(spare_.back());
            spare_.pop_back();
        }
        flights_.back().entries.swap(open);
    }
    // Every seq up to `done` completed: their writes are no longer pending. Visits the ranges
    // those seqs wrote, once per new `done`. A completed range keeps its entry (the next frame
    // writes it again: no allocation); entries left unwritten for long are dropped once they
    // outnumber the pending ones by far.
    void Prune(uint64_t done) {
        if (done <= done_) return;
        done_ = done;
        size_t n = 0;
        for (size_t f = 0; f < flights_.size(); ++f) {
            Flight& fl = flights_[f];
            if (fl.seq > done) {
                if (n != f) std::swap(flights_[n], fl);
                ++n;
                continue;
            }
            for (uint32_t i : fl.entries)
                if (e_[i].live != kNone && e_[i].seq == fl.seq) Retire(i); // else written again since
            fl.entries.clear();
            spare_.push_back(std::move(fl.entries));
        }
        flights_.resize(n);
        for (uint32_t p : stale_) {
            Bucket& bucket = buckets_[p];
            bucket.pages = 0;
            bucket.stale = false;
            for (const Item& r : bucket.items) bucket.pages |= PageMask(p, r.addr, r.end - 1);
        }
        stale_.clear();
        if (e_.size() > 4 * live_.size() + keep_idle_) Compact();
    }
    bool Empty() const { return live_.empty(); }
    size_t Size() const { return live_.size(); }
    size_t Entries() const { return e_.size(); } // pending and kept for reuse
    uint64_t Compactions() const { return compactions_; }

    // True if a pending write overlaps [addr, addr + size); *hit (optional): the overlapping one
    // with the latest epoch.
    bool Overlaps(uint64_t addr, uint64_t size, Range* hit = nullptr) const {
        return OverlapsAfter(addr, size, 0, hit);
    }
    // Also usable as retained write history: prune only to the oldest snapshot still needed.
    // Keep one history index per queue so another queue's commit cannot hide an open write.
    // Open writes always count; committed writes count only after `snap`. newest_seq receives
    // the largest overlapping sequence (kOpen when an overlapping write is still open).
    bool OverlapsAfter(uint64_t addr, uint64_t size, uint64_t snap, Range* hit = nullptr,
                       uint64_t* newest_seq = nullptr) const {
        bool any = false;
        if (newest_seq) *newest_seq = 0;
        if (live_.empty()) return false;
        const auto overlap = [&](uint32_t i) { // e_[i] overlaps the query
            const Entry& r = e_[i];
            if (r.seq != kOpen && r.seq <= snap) return;
            if (hit && (!any || r.epoch > hit->epoch)) *hit = Range{r.addr, r.size, r.epoch};
            if (newest_seq) *newest_seq = std::max(*newest_seq, r.seq);
            any = true;
        };
        const auto check = [&](uint32_t i) {
            const Entry& r = e_[i];
            if (r.addr < addr + size && addr < r.addr + r.size) overlap(i);
        };
        const uint64_t last = addr + (size ? size - 1 : 0);
        const uint64_t p0 = addr >> kBucketShift, p1 = last >> kBucketShift;
        if (p1 - p0 >= kWideBuckets) {
            for (uint32_t i : live_) check(i);
            return any;
        }
        for (uint32_t i : wide_) check(i);
        for (uint64_t p = p0; p <= p1 && p < buckets_.size(); ++p) {
            if (!(buckets_[p].pages & PageMask(p, addr, last))) continue;
            for (const Item& r : buckets_[p].items)
                // A write starting earlier was checked in a previous bucket.
                if (r.addr < addr + size && addr < r.end && (p == p0 || (r.addr >> kBucketShift) == p)) overlap(r.i);
        }
        return any;
    }

private:
    static constexpr int kBucketShift = 20;      // buckets of 1 MiB of guest address
    static constexpr uint64_t kWideBuckets = 64; // an entry or query covering 65 or more: wide_ / a walk
    static constexpr uint64_t kMaxBuckets = 1u << 16; // an entry past them (64 GiB, beyond guest memory): wide_ too
    static constexpr uint32_t kNone = UINT32_MAX;
    struct Item { // a pending entry in a bucket, with its range: a query reads e_ only for overlaps
        uint64_t addr, end;
        uint32_t i;
    };
    struct Bucket {
        std::vector<Item> items;
        uint64_t pages = 0; // one bit per 16 KiB; 0 without entries
        bool stale = false; // in stale_: an entry left, `pages` may hold its bits
    };
    struct Entry {
        uint64_t addr, size, epoch, seq;
        uint32_t live; // its place in live_ while its latest write is pending, else kNone
        uint8_t tgt;   // the target of its latest write
    };
    struct Flight { // a commit not completed yet: the entries whose latest write it held then
        uint64_t seq;
        std::vector<uint32_t> entries;
    };
    // The entries by range: a hash set of indices of e_ (open addressing, at most half full; nothing is
    // removed singly).
    struct Index {
        struct Slot {
            uint32_t hash, i = kNone;
        };
        std::vector<Slot> slots;
        size_t used = 0;
        template <class Eq>
        uint32_t Find(uint64_t h, Eq eq) const {
            if (slots.empty()) return kNone;
            for (size_t k = h & (slots.size() - 1);; k = (k + 1) & (slots.size() - 1)) {
                const Slot& s = slots[k];
                if (s.i == kNone || (s.hash == (uint32_t)h && eq(s.i))) return s.i;
            }
        }
        // the index found, else `add`, which is now in the set
        template <class Eq>
        uint32_t FindOrAdd(uint64_t h, uint32_t add, Eq eq) {
            const uint32_t i = Find(h, eq);
            if (i != kNone) return i;
            if (2 * (used + 1) > slots.size()) {
                std::vector<Slot> old(std::max<size_t>(64, 2 * slots.size()));
                old.swap(slots);
                for (const Slot& s : old)
                    if (s.i != kNone) Put(s);
            }
            Put({(uint32_t)h, add});
            ++used;
            return add;
        }
        void Put(Slot s) {
            size_t k = s.hash & (slots.size() - 1);
            while (slots[k].i != kNone) k = (k + 1) & (slots.size() - 1);
            slots[k] = s;
        }
        void Clear() {
            std::fill(slots.begin(), slots.end(), Slot{});
            used = 0;
        }
    };
    static uint64_t KeyHash(uint64_t addr, uint64_t size) {
        const uint64_t v = addr * 0x9e3779b97f4a7c15ull ^ (size + (size << 17));
        return v ^ (v >> 31);
    }
    static uint64_t PageMask(uint64_t bucket, uint64_t first, uint64_t last) {
        constexpr int shift = kBucketShift - 6;
        const unsigned lo = bucket == (first >> kBucketShift) ? (first >> shift) & 63 : 0;
        const unsigned hi = bucket == (last >> kBucketShift) ? (last >> shift) & 63 : 63;
        return (UINT64_MAX << lo) & (UINT64_MAX >> (63 - hi));
    }
    static bool IsWide(uint64_t p0, uint64_t p1) { return p1 - p0 >= kWideBuckets || p1 >= kMaxBuckets; }
    void AddToBuckets(uint32_t i) {
        const Entry& e = e_[i];
        const uint64_t p0 = e.addr >> kBucketShift, p1 = (e.addr + e.size - 1) >> kBucketShift;
        if (IsWide(p0, p1)) {
            wide_.push_back(i);
            return;
        }
        if (p1 >= buckets_.size()) buckets_.resize(std::max<size_t>(p1 + 1, 2 * buckets_.size()));
        for (uint64_t p = p0; p <= p1; ++p) {
            Bucket& bucket = buckets_[p];
            bucket.items.push_back({e.addr, e.addr + e.size, i});
            bucket.pages |= PageMask(p, e.addr, e.addr + e.size - 1);
        }
    }
    // Entry i's latest write completed: out of live_ and its buckets (whose page bits Prune sets anew).
    void Retire(uint32_t i) {
        Entry& e = e_[i];
        live_[e.live] = live_.back();
        e_[live_[e.live]].live = e.live;
        live_.pop_back();
        e.live = kNone;
        const uint64_t p0 = e.addr >> kBucketShift, p1 = (e.addr + e.size - 1) >> kBucketShift;
        if (IsWide(p0, p1)) {
            wide_.erase(std::find(wide_.begin(), wide_.end(), i));
            return;
        }
        for (uint64_t p = p0; p <= p1; ++p) {
            Bucket& bucket = buckets_[p];
            size_t k = 0;
            while (bucket.items[k].i != i) ++k;
            bucket.items[k] = bucket.items.back();
            bucket.items.pop_back();
            if (!bucket.stale) stale_.push_back((uint32_t)p);
            bucket.stale = true;
        }
    }
    // keeps the pending entries only (rare: after many ranges were written once and not again)
    void Compact() {
        compactions_++;
        std::vector<Entry> keep;
        keep.reserve(live_.size());
        for (uint32_t& i : live_) {
            keep.push_back(e_[i]);
            i = (uint32_t)keep.size() - 1;
        }
        e_.swap(keep);
        idx_.Clear();
        for (auto& o : open_) o.clear();
        for (Flight& f : flights_) f.entries.clear();
        for (Bucket& b : buckets_) b.items.clear(), b.pages = 0;
        wide_.clear();
        for (uint32_t i = 0; i < (uint32_t)e_.size(); ++i) {
            const Entry& e = e_[i];
            idx_.FindOrAdd(KeyHash(e.addr, e.size), i, [](uint32_t) { return false; });
            AddToBuckets(i);
            if (e.seq == kOpen) open_[e.tgt].push_back(i);
            else std::find_if(flights_.begin(), flights_.end(), [&](const Flight& f) { return f.seq == e.seq; })->entries.push_back(i);
        }
    }
    std::vector<Entry> e_;
    Index idx_;
    std::vector<uint32_t> live_; // pending entries
    std::vector<uint32_t> open_[kTargets]; // per target: entries whose latest write is in its open command buffer
    std::vector<Flight> flights_;
    std::vector<std::vector<uint32_t>> spare_; // empty lists of completed flights, for their capacity
    std::vector<Bucket> buckets_; // pending entries by 1 MiB: guest address >> kBucketShift
    std::vector<uint32_t> stale_; // buckets that entries left in this Prune
    std::vector<uint32_t> wide_;  // pending entries in no bucket (IsWide)
    uint64_t done_ = 0;          // the completed seq Prune last saw
    size_t keep_idle_;
    uint64_t compactions_ = 0;
};

} // namespace ps4gnm

#endif // PS4_GNM_PENDING_WRITES_H
