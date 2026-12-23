// Optional private build. Run only on a Dart worker isolate. No child processes.
#include <Python.h>
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdbool.h>

static _Atomic int64_t count, total, remaining;
static atomic_bool paused, busy;
#include "StudioReplayMux.h"
#define EXPORT __attribute__((visibility("default")))
EXPORT void studio_replay_pause(void) { atomic_store(&paused, true); }
EXPORT int64_t studio_replay_progress(int field) {
    return field == 0 ? count : field == 1 ? total : remaining;
}
EXPORT int studio_replay_reserve(void) {
    if (atomic_exchange(&busy,true)) return 0;
    count=0;total=0;remaining=-1;paused=false;
    return 1;
}
static PyObject *update(PyObject *self, PyObject *args) {
    long long a,b,c;
    if (!PyArg_ParseTuple(args,"LLL",&a,&b,&c)) return NULL;
    count=a;total=b;remaining=c;
    return PyBool_FromLong(paused);
}
static PyMethodDef progress={"report",update,METH_VARARGS,NULL};

static bool prepare(NSString *resources) {
    if (Py_IsInitialized()) return true;
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.write_bytecode=0;
    config.install_signal_handlers=0;
    config.site_import=0;
    config.module_search_paths_set=1;
    NSString *home=[resources stringByAppendingPathComponent:@"python"];
    PyStatus status=PyConfig_SetBytesString(&config,&config.home,home.fileSystemRepresentation);
    for (NSString *item in @[@"lib/python3.14",@"lib/python3.14/lib-dynload",@"yt-dlp.zip",@"packages"]) {
        if (PyStatus_Exception(status)) break;
        wchar_t *name=Py_DecodeLocale([home stringByAppendingPathComponent:item].fileSystemRepresentation,NULL);
        if (!name) { PyConfig_Clear(&config); return false; }
        status=PyWideStringList_Append(&config.module_search_paths,name);
        PyMem_RawFree(name);
    }
    if (!PyStatus_Exception(status)) status=Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) return false;
    PyEval_SaveThread();
    return true;
}

EXPORT int64_t studio_replay(const char *url,const char *dest) {
    @autoreleasepool {
        NSString *resources=NSBundle.mainBundle.resourcePath;
        int64_t result=-2;
        if (prepare(resources)) {
            NSString *video=nil, *audio=nil;
            PyGILState_STATE g=PyGILState_Ensure();
            PyObject *module=PyImport_ImportModule("studio_replay");
            PyObject *report=PyCFunction_New(&progress,NULL);
            PyObject *answer=module&&report?PyObject_CallMethod(module,"download","ssO",url,dest,report):NULL;
            if (answer && PyLong_Check(answer)) result=PyLong_AsLongLong(answer);
            if (answer && PyTuple_Check(answer)) {
                long long stamp;
                const char *v, *a;
                if(PyArg_ParseTuple(answer,"Lss",&stamp,&v,&a)){
                    result=stamp;
                    video=[NSString stringWithUTF8String:v];
                    audio=[NSString stringWithUTF8String:a];
                }
            }
            Py_XDECREF(answer);Py_XDECREF(module);Py_XDECREF(report);
            PyErr_Clear();
            PyGILState_Release(g);
            if (video && audio && !combine(video,audio,[NSString stringWithUTF8String:dest])) result=-4;
        }
        busy=false;
        return paused?-1:result;
    }
}
