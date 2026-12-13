// ScreenBridge 内置磁力引擎桥（自有代码，BSD libtorrent 之上的薄 C ABI）。
// 不使用任何 GPL 插件代码。Dart 侧经 dart:ffi 调用；所有返回的
// char* 均为 malloc 的 UTF-8 JSON，调用方用 sb_free 释放。
#pragma once

#ifdef _WIN32
#define SB_EXPORT __declspec(dllexport)
#else
#define SB_EXPORT __attribute__((visibility("default")))
#endif

extern "C" {

// 引擎版本串（探活；Dart 加载失败即视为本包未内置引擎）。
SB_EXPORT const char* sb_version();

// 创建会话。save_dir: 下载根目录（UTF-8）；resume_dir: 断点数据目录。
// 返回 0 成功，负数失败（sb_last_error 取原因）。
SB_EXPORT int sb_init(const char* save_dir, const char* resume_dir);
SB_EXPORT void sb_shutdown();
SB_EXPORT const char* sb_last_error();

// 添加磁力（先暂停取元数据 + 顺序下载）。返回任务 id（>0），失败 -1。
// 已存在相同 magnet 时返回已有 id。
SB_EXPORT int sb_add_magnet(const char* magnet_uri);

// 任务列表 JSON: [{id,name,state,progress,size,downloaded,dl,ul,
//   eta,ratio,seeds,peers,hasMetadata,error}]
// state: meta|downloading|seeding|paused|checking|error|finished
SB_EXPORT char* sb_list_json();

// 文件列表 JSON: {ready:bool, files:[{index,name,size,progress,priority}]}
// priority: 0 跳过，1 下载。
SB_EXPORT char* sb_files_json(int id);

// 设置文件优先级：csv 如 "0,1,1,0"（与文件顺序对应）。
SB_EXPORT int sb_set_file_priorities(int id, const char* csv);

SB_EXPORT int sb_pause(int id);
SB_EXPORT int sb_resume(int id);
// delete_files != 0 连文件一起删。
SB_EXPORT int sb_remove(int id, int delete_files);

// 文件在磁盘上的绝对路径（UTF-8）；未知返回空串。
SB_EXPORT char* sb_file_path(int id, int file_index);

// 边下边播：把 [offset, offset+len) 覆盖的 piece 设为最高优先 +
// 递增 deadline（seek 时调用）。返回覆盖的 piece 数，失败 -1。
SB_EXPORT int sb_prioritize_range(int id, int file_index,
                                  long long offset, long long len);

// [offset, offset+len) 覆盖的 piece 是否全部已下载：1 是 0 否 -1 未知。
SB_EXPORT int sb_range_complete(int id, int file_index,
                                long long offset, long long len);

// 保存全部断点数据（暂停/退出前调用，异步落盘由 alert 线程完成）。
SB_EXPORT void sb_save_resume_all();

SB_EXPORT void sb_free(char* p);
}
