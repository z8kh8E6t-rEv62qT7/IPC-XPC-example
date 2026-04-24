#import <Foundation/Foundation.h>

#import "../Shared/BrokerXPCProtocol.h"
#include "../Shared/SharedLogging.hpp"
#include "../Shared/SharedState.hpp"

#include <cerrno>
#include <atomic>
#include <fcntl.h>
#include <new>
#include <semaphore.h>
#include <string>
#include <sys/mman.h>
#include <unistd.h>

typedef void (^BrokerCompletionBlock)(BOOL success, NSString *finalMessage);
typedef void (^BrokerSessionFinishBlock)(id session);

static std::string ToStdString(NSString *value) {
    if (value == nil) {
        return {};
    }
    const char *utf8 = [value UTF8String];
    return utf8 == nullptr ? std::string() : std::string(utf8);
}

static NSString *ToNSString(const char *value) {
    if (value == nullptr || value[0] == '\0') {
        return @"";
    }
    NSString *result = [NSString stringWithUTF8String:value];
    return result == nil ? @"" : result;
}

static NSString *ReadPipeText(NSPipe *pipe) {
    if (pipe == nil) {
        return @"";
    }
    NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
    if ([data length] == 0) {
        return @"";
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text == nil ? @"" : [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *WorkerPathFromBundle(void) {
    NSString *path = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"IPCWorkerPath"];
    return path == nil ? @"" : path;
}

static NSString *CreateSharedMemoryName(void) {
    return [NSString stringWithFormat:@"/ixpc-%08x-%05d",
                                      arc4random(),
                                      static_cast<int>(getpid() % 100000)];
}

static NSString *CreateSemaphoreName(void) {
    return [NSString stringWithFormat:@"/ixpc-sem-%08x-%05d",
                                      arc4random(),
                                      static_cast<int>(getpid() % 100000)];
}

@interface BrokerTaskSession : NSObject
- (instancetype)initWithFilePath:(NSString *)filePath
                         message:(NSString *)message
                        progress:(id<BrokerProgressProtocol>)progress
                      completion:(BrokerCompletionBlock)completion
                        onFinish:(BrokerSessionFinishBlock)onFinish;
- (void)start;
@end

@implementation BrokerTaskSession {
    NSString *_filePath;
    NSString *_message;
    id<BrokerProgressProtocol> _progress;
    BrokerCompletionBlock _completion;
    BrokerSessionFinishBlock _onFinish;
    dispatch_queue_t _queue;
    dispatch_queue_t _semaphoreWaitQueue;
    NSTask *_task;
    NSPipe *_stdoutPipe;
    NSPipe *_stderrPipe;
    int _fd;
    void *_mapping;
    IPCShared::SharedState *_state;
    std::string _shmName;
    sem_t *_semaphore;
    std::string _semName;
    std::atomic<bool> _stopSemaphoreWait;
    BOOL _semaphoreWaitStarted;
    BOOL _semaphoreClosed;
    BOOL _semaphoreUnlinked;
    BOOL _finished;
    uint32_t _lastLoggedProgress;
}

- (instancetype)initWithFilePath:(NSString *)filePath
                         message:(NSString *)message
                        progress:(id<BrokerProgressProtocol>)progress
                      completion:(BrokerCompletionBlock)completion
                        onFinish:(BrokerSessionFinishBlock)onFinish {
    self = [super init];
    if (self) {
        _filePath = [filePath copy];
        _message = [message copy];
        _progress = progress;
        _completion = [completion copy];
        _onFinish = [onFinish copy];
        _queue = dispatch_queue_create("app.sevenzip.broker.task-session", DISPATCH_QUEUE_SERIAL);
        _semaphoreWaitQueue = dispatch_queue_create("app.sevenzip.broker.semaphore-wait", DISPATCH_QUEUE_SERIAL);
        _fd = -1;
        _mapping = MAP_FAILED;
        _state = nullptr;
        _semaphore = SEM_FAILED;
        _stopSemaphoreWait.store(false, std::memory_order_relaxed);
        _semaphoreWaitStarted = NO;
        _semaphoreClosed = NO;
        _semaphoreUnlinked = NO;
        _finished = NO;
        _lastLoggedProgress = UINT32_MAX;
    }
    return self;
}

- (void)start {
    dispatch_async(_queue, ^{
        IPCLog::appendLine("Broker", "session start path=" + ToStdString(self->_filePath));

        NSString *errorMessage = nil;
        if (![self createSharedMemoryWithError:&errorMessage]) {
            [self finishOnQueueWithSuccess:NO message:errorMessage];
            return;
        }

        if (![self createSemaphoreWithError:&errorMessage]) {
            [self finishOnQueueWithSuccess:NO message:errorMessage];
            return;
        }

        if (![self configureTaskWithError:&errorMessage]) {
            [self finishOnQueueWithSuccess:NO message:errorMessage];
            return;
        }

        [self startSemaphoreWaiterOnQueue];

        NSError *launchError = nil;
        if (![self->_task launchAndReturnError:&launchError]) {
            NSString *message = [NSString stringWithFormat:@"Worker launch failed: %@",
                                                           launchError.localizedDescription ?: @"unknown error"];
            IPCShared::setError(self->_state, static_cast<uint32_t>(getpid()), [message UTF8String]);
            [self finishOnQueueWithSuccess:NO message:message];
            return;
        }

        IPCLog::appendLine("Broker", "worker launched shm=" + self->_shmName +
                                     " sem=" + self->_semName);
    });
}

- (BOOL)createSharedMemoryWithError:(NSString **)error {
    for (int attempt = 0; attempt < 8; ++attempt) {
        NSString *candidate = CreateSharedMemoryName();
        int fd = shm_open([candidate UTF8String], O_CREAT | O_EXCL | O_RDWR, 0600);
        if (fd == -1 && errno == EEXIST) {
            continue;
        }
        if (fd == -1) {
            if (error != nullptr) {
                *error = [NSString stringWithFormat:@"shm_open failed: %s", strerror(errno)];
            }
            return NO;
        }

        _fd = fd;
        _shmName = ToStdString(candidate);
        break;
    }

    if (_fd == -1) {
        if (error != nullptr) {
            *error = @"shm_open failed: could not allocate a unique short name";
        }
        return NO;
    }

    if (ftruncate(_fd, static_cast<off_t>(sizeof(IPCShared::SharedState))) == -1) {
        if (error != nullptr) {
            *error = [NSString stringWithFormat:@"ftruncate failed: %s", strerror(errno)];
        }
        return NO;
    }

    _mapping = mmap(nullptr,
                    sizeof(IPCShared::SharedState),
                    PROT_READ | PROT_WRITE,
                    MAP_SHARED,
                    _fd,
                    0);
    if (_mapping == MAP_FAILED) {
        if (error != nullptr) {
            *error = [NSString stringWithFormat:@"mmap failed: %s", strerror(errno)];
        }
        return NO;
    }

    _state = new (_mapping) IPCShared::SharedState();
    IPCLog::appendLine("Broker", "shm created name=" + _shmName);
    return YES;
}

- (BOOL)createSemaphoreWithError:(NSString **)error {
    for (int attempt = 0; attempt < 8; ++attempt) {
        NSString *candidate = CreateSemaphoreName();
        sem_t *semaphore = sem_open([candidate UTF8String], O_CREAT | O_EXCL, 0600, 0);
        if (semaphore == SEM_FAILED && errno == EEXIST) {
            continue;
        }
        if (semaphore == SEM_FAILED) {
            if (error != nullptr) {
                *error = [NSString stringWithFormat:@"sem_open failed: %s", strerror(errno)];
            }
            return NO;
        }

        _semaphore = semaphore;
        _semName = ToStdString(candidate);
        break;
    }

    if (_semaphore == SEM_FAILED) {
        if (error != nullptr) {
            *error = @"sem_open failed: could not allocate a unique short name";
        }
        return NO;
    }

    IPCLog::appendLine("Broker", "sem created name=" + _semName);
    return YES;
}

- (BOOL)configureTaskWithError:(NSString **)error {
    NSString *workerPath = WorkerPathFromBundle();
    if ([workerPath length] == 0) {
        if (error != nullptr) {
            *error = @"Worker path is missing from XPC service Info.plist";
        }
        return NO;
    }

    if (![[NSFileManager defaultManager] isExecutableFileAtPath:workerPath]) {
        if (error != nullptr) {
            *error = [NSString stringWithFormat:@"Worker is not executable at path: %@", workerPath];
        }
        return NO;
    }

    _stdoutPipe = [NSPipe pipe];
    _stderrPipe = [NSPipe pipe];
    _task = [[NSTask alloc] init];
    [_task setExecutableURL:[NSURL fileURLWithPath:workerPath]];
    [_task setArguments:@[_filePath ?: @"", _message ?: @""]];
    [_task setStandardOutput:_stdoutPipe];
    [_task setStandardError:_stderrPipe];

    NSMutableDictionary<NSString *, NSString *> *environment = [[[NSProcessInfo processInfo] environment] mutableCopy];
    environment[@"IPC_SHM_NAME"] = [NSString stringWithUTF8String:_shmName.c_str()];
    environment[@"IPC_SEM_NAME"] = [NSString stringWithUTF8String:_semName.c_str()];
    [_task setEnvironment:environment];

    __weak BrokerTaskSession *weakSelf = self;
    [_task setTerminationHandler:^(NSTask *terminatedTask) {
        BrokerTaskSession *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        dispatch_async(strongSelf->_queue, ^{
            [strongSelf handleTaskTerminationOnQueue:terminatedTask];
        });
    }];

    IPCLog::appendLine("Broker", "task configured worker=" + ToStdString(workerPath) +
                                 " IPC_SHM_NAME=" + _shmName +
                                 " IPC_SEM_NAME=" + _semName);
    return YES;
}

- (void)startSemaphoreWaiterOnQueue {
    if (_semaphore == SEM_FAILED || _semaphoreWaitStarted) {
        return;
    }

    _semaphoreWaitStarted = YES;
    _stopSemaphoreWait.store(false, std::memory_order_release);

    dispatch_async(_semaphoreWaitQueue, ^{
        IPCLog::appendLine("Broker", "sem wait loop start name=" + self->_semName);

        while (!self->_stopSemaphoreWait.load(std::memory_order_acquire)) {
            if (sem_wait(self->_semaphore) == -1) {
                if (errno == EINTR) {
                    continue;
                }

                NSString *message = [NSString stringWithFormat:@"sem_wait failed: %s", strerror(errno)];
                IPCLog::appendLine("Broker", ToStdString(message));
                dispatch_async(self->_queue, ^{
                    [self finishOnQueueWithSuccess:NO message:message];
                });
                break;
            }

            if (self->_stopSemaphoreWait.load(std::memory_order_acquire)) {
                break;
            }

            IPCLog::appendLine("Broker", "sem wait woke name=" + self->_semName);
            dispatch_async(self->_queue, ^{
                [self emitProgressOnQueue];
            });
        }

        IPCLog::appendLine("Broker", "sem wait loop stop name=" + self->_semName);
        dispatch_async(self->_queue, ^{
            [self closeSemaphoreOnQueue];
        });
    });
}

- (void)emitProgressOnQueue {
    if (_finished || _state == nullptr) {
        return;
    }

    uint32_t progress = _state->progress.load(std::memory_order_relaxed);
    NSString *fileName = [self currentFileSnapshotAllowUnlocked:NO];
    if (fileName == nil) {
        fileName = @"";
    }

    [_progress taskDidUpdateProgress:@(progress) fileName:fileName];

    if (_lastLoggedProgress == UINT32_MAX || progress == 0 || progress == 100 || progress >= _lastLoggedProgress + 10) {
        _lastLoggedProgress = progress;
        IPCLog::appendLine("Broker", "progress=" + std::to_string(progress) + " file=" + ToStdString(fileName));
    }
}

- (void)stopSemaphoreWaiterOnQueue {
    _stopSemaphoreWait.store(true, std::memory_order_release);
    if (_semaphore == SEM_FAILED) {
        return;
    }

    if (sem_post(_semaphore) == -1) {
        IPCLog::appendLine("Broker", IPCLog::errnoMessage("sem_post stop waiter"));
    }
}

- (void)unlinkSemaphoreOnQueue {
    if (_semName.empty() || _semaphoreUnlinked) {
        return;
    }

    if (sem_unlink(_semName.c_str()) == -1 && errno != ENOENT) {
        IPCLog::appendLine("Broker", IPCLog::errnoMessage("sem_unlink"));
    } else {
        IPCLog::appendLine("Broker", "sem unlinked name=" + _semName);
    }
    _semaphoreUnlinked = YES;
}

- (void)closeSemaphoreOnQueue {
    if (_semaphore == SEM_FAILED || _semaphoreClosed) {
        return;
    }

    if (sem_close(_semaphore) == -1) {
        IPCLog::appendLine("Broker", IPCLog::errnoMessage("sem_close"));
    } else {
        IPCLog::appendLine("Broker", "sem closed name=" + _semName);
    }

    _semaphore = SEM_FAILED;
    _semaphoreClosed = YES;
}

- (NSString *)currentFileSnapshotAllowUnlocked:(BOOL)allowUnlocked {
    if (_state == nullptr) {
        return @"";
    }

    uint32_t pid = static_cast<uint32_t>(getpid());
    bool locked = IPCShared::tryLock(_state, pid);
    if (!locked && !allowUnlocked) {
        return nil;
    }

    NSString *fileName = ToNSString(_state->current_file);
    if (locked) {
        IPCShared::unlock(_state);
    }
    return fileName;
}

- (NSString *)errorSnapshotAllowUnlocked:(BOOL)allowUnlocked {
    if (_state == nullptr) {
        return @"";
    }

    uint32_t pid = static_cast<uint32_t>(getpid());
    bool locked = IPCShared::tryLock(_state, pid);
    if (!locked && !allowUnlocked) {
        return nil;
    }

    NSString *error = ToNSString(_state->error_message);
    if (locked) {
        IPCShared::unlock(_state);
    }
    return error;
}

- (void)handleTaskTerminationOnQueue:(NSTask *)terminatedTask {
    if (_finished) {
        return;
    }

    int exitCode = [terminatedTask terminationStatus];
    uint32_t status = _state == nullptr ? IPCShared::kStatusFailed : _state->status.load(std::memory_order_acquire);
    uint32_t progress = _state == nullptr ? 0 : _state->progress.load(std::memory_order_relaxed);
    NSString *currentFile = [self currentFileSnapshotAllowUnlocked:YES];
    NSString *workerError = [self errorSnapshotAllowUnlocked:YES];
    NSString *stdoutText = ReadPipeText(_stdoutPipe);
    NSString *stderrText = ReadPipeText(_stderrPipe);

    BOOL success = (exitCode == 0 && status == IPCShared::kStatusSucceeded);
    NSString *message = nil;
    if (success) {
        message = [stdoutText length] > 0
            ? stdoutText
            : [NSString stringWithFormat:@"Completed %@ at %u%%", currentFile ?: @"", progress];
    } else if ([workerError length] > 0) {
        message = workerError;
    } else if ([stderrText length] > 0) {
        message = [NSString stringWithFormat:@"Worker failed with exit %d: %@", exitCode, stderrText];
    } else {
        message = [NSString stringWithFormat:@"Worker failed with exit %d and shared status %u", exitCode, status];
    }

    IPCLog::appendLine("Broker", "worker terminated success=" + std::string(success ? "true" : "false") +
                                     " exit=" + std::to_string(exitCode) +
                                     " status=" + std::to_string(status));
    [self finishOnQueueWithSuccess:success message:message];
}

- (void)finishOnQueueWithSuccess:(BOOL)success message:(NSString *)message {
    if (_finished) {
        return;
    }
    _finished = YES;

    if (_semaphore != SEM_FAILED) {
        [self stopSemaphoreWaiterOnQueue];
        [self unlinkSemaphoreOnQueue];
        if (!_semaphoreWaitStarted) {
            [self closeSemaphoreOnQueue];
        }
    }

    IPCLog::appendLine("Broker", "finish success=" + std::string(success ? "true" : "false") +
                                 " message=" + ToStdString(message ?: @""));

    if (_state != nullptr) {
        _state->~SharedState();
        _state = nullptr;
    }
    if (_mapping != MAP_FAILED) {
        munmap(_mapping, sizeof(IPCShared::SharedState));
        _mapping = MAP_FAILED;
    }
    if (_fd != -1) {
        close(_fd);
        _fd = -1;
    }
    if (!_shmName.empty()) {
        shm_unlink(_shmName.c_str());
        IPCLog::appendLine("Broker", "shm unlinked name=" + _shmName);
        _shmName.clear();
    }

    BrokerCompletionBlock completion = [_completion copy];
    BrokerSessionFinishBlock onFinish = [_onFinish copy];
    _completion = nil;
    _onFinish = nil;
    _progress = nil;

    if (completion != nil) {
        completion(success, message ?: @"");
    }
    if (onFinish != nil) {
        onFinish(self);
    }
}

@end

@interface BrokerService : NSObject <BrokerXPCProtocol>
@end

@implementation BrokerService {
    NSMutableSet<BrokerTaskSession *> *_sessions;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessions = [NSMutableSet set];
    }
    return self;
}

- (void)startTaskForFile:(NSString *)filePath
                 message:(NSString *)message
                progress:(id<BrokerProgressProtocol>)progress
              completion:(void (^)(BOOL success, NSString *finalMessage))completion {
    IPCLog::appendLine("Broker", "received request path=" + ToStdString(filePath) +
                                 " message=" + ToStdString(message));

    __weak BrokerService *weakSelf = self;
    BrokerTaskSession *session = [[BrokerTaskSession alloc] initWithFilePath:filePath
                                                                     message:message
                                                                    progress:progress
                                                                  completion:completion
                                                                    onFinish:^(id finishedSession) {
        BrokerService *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        @synchronized (strongSelf) {
            [strongSelf->_sessions removeObject:finishedSession];
        }
    }];

    @synchronized (self) {
        [_sessions addObject:session];
    }
    [session start];
}

@end

@interface ServiceDelegate : NSObject <NSXPCListenerDelegate>
@end

@implementation ServiceDelegate

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)newConnection {
    (void)listener;
    NSXPCInterface *brokerInterface = [NSXPCInterface interfaceWithProtocol:@protocol(BrokerXPCProtocol)];
    NSXPCInterface *progressInterface = [NSXPCInterface interfaceWithProtocol:@protocol(BrokerProgressProtocol)];
    [brokerInterface setInterface:progressInterface
                       forSelector:@selector(startTaskForFile:message:progress:completion:)
                      argumentIndex:2
                            ofReply:NO];

    newConnection.exportedInterface = brokerInterface;
    newConnection.exportedObject = [[BrokerService alloc] init];
    [newConnection resume];

    IPCLog::appendLine("Broker", "accepted XPC connection");
    return YES;
}

@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    IPCLog::appendLine("Broker", "service main");

    ServiceDelegate *delegate = [[ServiceDelegate alloc] init];
    NSXPCListener *listener = [NSXPCListener serviceListener];
    listener.delegate = delegate;
    [listener resume];
    return 0;
}
