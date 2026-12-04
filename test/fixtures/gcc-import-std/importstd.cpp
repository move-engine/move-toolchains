import std;
#ifdef IMPORT_FIRST
import first;
#else
bool first();
#endif
int main()
{
    return first() && std::format("{:?}", "two") == "\"two\"" ? 0 : 1;
}

