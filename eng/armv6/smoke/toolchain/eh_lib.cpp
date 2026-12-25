// The library side of eh_main.cpp.
#include <stdexcept>
#include <string>

namespace
{
struct Count
{
    int* counter;
    ~Count() { ++*counter; }
};
}

// Throws through a frame whose destructor must run.
void lib_throw(int* destroyed)
{
    Count count{destroyed};
    throw std::runtime_error("from lib");
}

// Catches what the executable's callback throws.
bool lib_catch(void (*callback)())
{
    try
    {
        callback();
    }
    catch (const std::logic_error& e)
    {
        return std::string(e.what()) == "from exe";
    }
    return false;
}
