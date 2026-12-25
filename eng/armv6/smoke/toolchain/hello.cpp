#include <iostream>
#include <string>
#include <vector>

int main()
{
    std::vector<std::string> words{"hello", "from", "C++"};
    std::string line;
    for (const std::string& word : words)
        line += (line.empty() ? "" : " ") + word;
    std::cout << line << std::endl;
    return 0;
}
