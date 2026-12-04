

export module first;
import std;
export bool first()
{
    return std::format("{:?}", "one") == "\"one\"";
}

