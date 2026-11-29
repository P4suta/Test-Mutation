#include <stdio.h>
#include <stdlib.h>

int main(void)
{
    const char *output = getenv("TEST_MUTATION_PROBE_VERSION");
    const char *error = getenv("TEST_MUTATION_PROBE_DIAGNOSTIC");
    const char *status = getenv("TEST_MUTATION_PROBE_EXIT");

    if (output)
        fputs(output, stdout);
    if (error)
        fputs(error, stderr);
    return status ? atoi(status) : 0;
}
