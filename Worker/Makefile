CXX := xcrun clang++
OUT_DIR := ../build
TARGET := $(OUT_DIR)/MinimalWorker
CXXFLAGS := -std=c++17 -Wall -Wextra -Wpedantic -I../Shared

.PHONY: all clean

all: $(TARGET)

$(TARGET): worker.cpp ../Shared/SharedState.hpp ../Shared/SharedLogging.hpp
	mkdir -p $(OUT_DIR)
	$(CXX) $(CXXFLAGS) worker.cpp -o $(TARGET)

clean:
	rm -f $(TARGET)
