#pragma once
inline int& thread_state() {
    static thread_local int value;
    return value;
}
