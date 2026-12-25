// Each case that passes sets one bit of the score.
#include <cstdio>
#include <exception>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

void lib_throw(int* destroyed);
bool lib_catch(void (*callback)());
extern "C" int c_frame(void (*callback)(int*), int* value);

static void throw_logic_error() { throw std::logic_error("from exe"); }
static void throw_twice(int* value) { throw *value * 2; }

int main()
{
    int score = 0;

    int destroyed = 0;
    try
    {
        lib_throw(&destroyed);
    }
    catch (const std::runtime_error& e)
    {
        if (destroyed == 1 && std::string(e.what()) == "from lib")
            score |= 1;
    }

    if (lib_catch(throw_logic_error))
        score |= 2;

    int value = 21;
    try
    {
        c_frame(throw_twice, &value);
    }
    catch (int thrown)
    {
        if (thrown == 42)
            score |= 4;
    }

    std::exception_ptr error;
    std::thread thread([&error] {
        try
        {
            throw std::range_error("from thread");
        }
        catch (...)
        {
            error = std::current_exception();
        }
    });
    thread.join();
    try
    {
        std::rethrow_exception(error);
    }
    catch (const std::range_error& e)
    {
        if (std::string(e.what()) == "from thread")
            score |= 8;
    }

    // Thrown by libstdc++, which GCC built.
    std::vector<int> numbers(3);
    try
    {
        numbers.at(3) = 1;
    }
    catch (const std::out_of_range&)
    {
        score |= 16;
    }
    try
    {
        std::stod("not a number");
    }
    catch (const std::invalid_argument&)
    {
        if (std::stod("2.5") == 2.5)
            score |= 32;
    }

    std::printf("EH score=%d\n", score);
    return score == 63 ? 0 : 1;
}
