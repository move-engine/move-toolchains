export module first;
import std;

export bool first()
{
    return std::format("{:?}", "one") == "\"one\"" &&
           std::format("{}:{}:{} [{}]: {}", "move.cpp", 12, 3, "run", "failure") ==
               "move.cpp:12:3 [run]: failure";
}
