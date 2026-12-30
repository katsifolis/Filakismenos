// SPDX-License-Identifier: GPL-2.0-or-later
// PS4Recomp - runs recorded closures in order on a thread of their own (Metal4Backend with
// PS4_GNM_METAL_THREAD=1: the raw Metal calls behind the encoder's decisions).
//
// One producer at a time (Metal4Backend: the holder of the encoder's state). Records are packed into
// blocks; a full block is handed over at once, a partly filled one by Kick. A block's records run,
// and their captures die, on the thread, in the order of the Push calls.
#ifndef PS4_GNM_COMMAND_THREAD_H
#define PS4_GNM_COMMAND_THREAD_H

#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <new>
#include <thread>
#include <type_traits>
#include <utility>
#include <vector>

namespace ps4gnm {

class GnmCommandThread {
public:
    GnmCommandThread() : thread_([this] { Run(); }) {}
    // Runs everything pushed so far, then ends the thread.
    ~GnmCommandThread() {
        Kick();
        {
            std::lock_guard<std::mutex> lk(mu_);
            stop_ = true;
        }
        cv_.notify_one();
        thread_.join();
    }

    template <class F>
    void Push(F&& f) {
        using R = Record<std::decay_t<F>>;
        static_assert(alignof(R) <= alignof(std::max_align_t) && sizeof(R) <= kBlockBytes, "record too large for a block");
        constexpr size_t n = (sizeof(R) + alignof(std::max_align_t) - 1) & ~(alignof(std::max_align_t) - 1);
        if (cur_ && cur_->used + n > kBlockBytes) Kick();
        if (!cur_) cur_ = NewBlock();
        R* r = new (cur_->mem + cur_->used) R{{&R::Invoke, n}, std::forward<F>(f)};
        (void)r;
        cur_->used += n;
    }

    // Hands over what was pushed: the thread runs it without further calls.
    void Kick() {
        if (!cur_ || !cur_->used) return;
        {
            std::lock_guard<std::mutex> lk(mu_);
            ready_.push_back(std::move(cur_));
        }
        cv_.notify_one();
    }

private:
    static constexpr size_t kBlockBytes = 32u << 10;
    struct Block {
        alignas(std::max_align_t) unsigned char mem[kBlockBytes];
        size_t used = 0;
    };
    struct Header {
        void (*invoke)(Header*);
        size_t size;
    };
    template <class F>
    struct Record {
        Header h;
        F f;
        static void Invoke(Header* h) {
            Record* r = reinterpret_cast<Record*>(h);
            r->f();
            r->~Record();
        }
    };

    std::unique_ptr<Block> NewBlock() {
        std::lock_guard<std::mutex> lk(mu_);
        if (free_.empty()) return std::unique_ptr<Block>(new Block); // (mem is left uninitialized)
        std::unique_ptr<Block> b = std::move(free_.back());
        free_.pop_back();
        return b;
    }

    void Run() {
        pthread_setname_np("GNM Metal");
        // on the frame's critical path, as the encoder thread
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        std::unique_lock<std::mutex> lk(mu_);
        for (;;) {
            cv_.wait(lk, [&] { return stop_ || !ready_.empty(); });
            if (ready_.empty()) return; // stop_, and everything handed over has run
            std::unique_ptr<Block> b = std::move(ready_.front());
            ready_.pop_front();
            lk.unlock();
            @autoreleasepool {
                for (size_t at = 0; at < b->used;) {
                    Header* h = reinterpret_cast<Header*>(b->mem + at);
                    at += h->size;
                    h->invoke(h);
                }
            }
            b->used = 0;
            lk.lock();
            free_.push_back(std::move(b));
        }
    }

    std::unique_ptr<Block> cur_; // the producer's
    std::mutex mu_;
    std::condition_variable cv_;
    std::deque<std::unique_ptr<Block>> ready_; // under mu_
    std::vector<std::unique_ptr<Block>> free_; // under mu_
    bool stop_ = false;                        // under mu_
    std::thread thread_;                       // last: it uses the members above
};

} // namespace ps4gnm

#endif // PS4_GNM_COMMAND_THREAD_H
