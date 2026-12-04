import std;
import first;

int main()
{
    const auto context = std::format("{}\n\tcontext: {}:{}:{} [{}]",
                                     "failure", "move.cpp", 12, 3, "run");
    return first() && std::format("{:?}", "two") == "\"two\"" &&
           context == "failure\n\tcontext: move.cpp:12:3 [run]" ? 0 : 1;
}
