#include "state.hpp"
#include <thread>
int* imported_address();
int main() {
    if (imported_address() != &thread_state() || thread_state() != 0) return 1;
    thread_state() = 7;
    bool independent = false;
    std::thread worker([&] {
        if (thread_state() != 0 || imported_address() != &thread_state()) return;
        *imported_address() = 9;
        independent = thread_state() == 9;
    });
    worker.join();
    return independent && thread_state() == 7 ? 0 : 2;
}
