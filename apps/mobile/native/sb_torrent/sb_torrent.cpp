// ScreenBridge 内置磁力引擎桥实现（自有代码）。
//
// 设计取舍（包体精简优先）：
// - 只链 libtorrent 本体（BSD），编译期关 OpenSSL/WebTorrent/i2p，
//   因此 https tracker/web-seed 不支持，http/udp tracker + DHT/PEX/LSD
//   照常——绝大多数磁力靠 DHT 即可找到 peer。
// - HTTP 流服务器不在 C++ 里写：Dart 侧 HttpServer 读文件区间，
//   经 sb_prioritize_range/sb_range_complete 做 piece 优先与等待，
//   C++ 只管引擎，桥面最小。
// - 任务以桥内自增 id 标识，info-hash 由 Dart 从磁力链接解析持久化，
//   避免依赖 libtorrent hash 格式化 API。
#include "sb_torrent.h"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/entry.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/write_resume_data.hpp>

namespace lt = libtorrent;

namespace {

std::mutex g_mu;
std::unique_ptr<lt::session> g_session;
std::string g_save_dir;
std::string g_resume_dir;
std::string g_last_error;
std::atomic<bool> g_alert_run{false};
std::thread g_alert_thread;

struct Task {
  int id = 0;
  std::string magnet;
  lt::torrent_handle handle;
  bool user_paused = true;  // 添加时先暂停选文件
};
std::map<int, Task> g_tasks;
int g_next_id = 1;

std::string json_escape(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else {
          out += static_cast<char>(c);
        }
    }
  }
  return out;
}

char* dup_cstr(const std::string& s) {
  char* p = static_cast<char*>(std::malloc(s.size() + 1));
  if (!p) return nullptr;
  std::memcpy(p, s.data(), s.size() + 1);
  return p;
}

std::string resume_path(int id) {
  return g_resume_dir + "/" + std::to_string(id) + ".resume";
}

// alert 线程：落盘断点数据；其余状态 Dart 轮询 status 即可。
void alert_loop() {
  while (g_alert_run.load()) {
    if (!g_session) break;
    std::vector<lt::alert*> alerts;
    g_session->wait_for_alert(std::chrono::milliseconds(500));
    g_session->pop_alerts(&alerts);
    for (lt::alert* a : alerts) {
      if (auto* rd = lt::alert_cast<lt::save_resume_data_alert>(a)) {
        std::lock_guard<std::mutex> lock(g_mu);
        for (auto& kv : g_tasks) {
          if (kv.second.handle == rd->handle) {
            lt::entry e = lt::write_resume_data(rd->params);
            std::ofstream out(resume_path(kv.first),
                              std::ios::binary | std::ios::trunc);
            lt::bencode(std::ostream_iterator<char>(out), e);
            break;
          }
        }
      }
    }
  }
}

Task* find_task(int id) {
  auto it = g_tasks.find(id);
  return it == g_tasks.end() ? nullptr : &it->second;
}

const char* state_name(const lt::torrent_status& st, bool user_paused) {
  if (st.errc) return "error";
  if (!st.has_metadata) return "meta";
  if (user_paused || (st.flags & lt::torrent_flags::paused)) return "paused";
  switch (st.state) {
    case lt::torrent_status::checking_files:
    case lt::torrent_status::checking_resume_data:
      return "checking";
    case lt::torrent_status::downloading_metadata:
      return "meta";
    case lt::torrent_status::finished:
      return "finished";
    case lt::torrent_status::seeding:
      return "seeding";
    default:
      return st.is_seeding ? "seeding" : "downloading";
  }
}

}  // namespace

extern "C" {

const char* sb_version() { return "sb_torrent 1 (libtorrent)"; }

const char* sb_last_error() { return g_last_error.c_str(); }

int sb_init(const char* save_dir, const char* resume_dir) {
  std::lock_guard<std::mutex> lock(g_mu);
  if (g_session) return 0;
  if (!save_dir || !resume_dir) {
    g_last_error = "save_dir/resume_dir required";
    return -1;
  }
  g_save_dir = save_dir;
  g_resume_dir = resume_dir;
  try {
    lt::settings_pack pack;
    pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:0,[::]:0");
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, true);
    pack.set_bool(lt::settings_pack::enable_upnp, true);
    pack.set_bool(lt::settings_pack::enable_natpmp, true);
    pack.set_int(lt::settings_pack::alert_mask,
                 lt::alert_category::error | lt::alert_category::status |
                     lt::alert_category::storage);
    // 顺序下载场景下多连接抢带宽无益，限制连接数省电/省内存。
    pack.set_int(lt::settings_pack::connections_limit, 200);
    pack.set_int(lt::settings_pack::active_downloads, 3);
    pack.set_int(lt::settings_pack::active_seeds, 3);
    lt::session_params params(pack);
    g_session = std::make_unique<lt::session>(params);
  } catch (const std::exception& e) {
    g_last_error = e.what();
    g_session.reset();
    return -2;
  }
  g_alert_run = true;
  g_alert_thread = std::thread(alert_loop);
  return 0;
}

void sb_shutdown() {
  sb_save_resume_all();
  g_alert_run = false;
  if (g_alert_thread.joinable()) g_alert_thread.join();
  std::lock_guard<std::mutex> lock(g_mu);
  g_tasks.clear();
  g_session.reset();
}

int sb_add_magnet(const char* magnet_uri) {
  std::lock_guard<std::mutex> lock(g_mu);
  if (!g_session || !magnet_uri) {
    g_last_error = "engine not initialized";
    return -1;
  }
  std::string magnet = magnet_uri;
  for (auto& kv : g_tasks) {
    if (kv.second.magnet == magnet) return kv.first;
  }
  lt::error_code ec;
  lt::add_torrent_params atp = lt::parse_magnet_uri(magnet, ec);
  if (ec) {
    g_last_error = ec.message();
    return -1;
  }
  atp.save_path = g_save_dir;
  // 先暂停取元数据选文件；顺序下载便于边下边播。
  atp.flags |= lt::torrent_flags::paused |
               lt::torrent_flags::sequential_download;
  atp.flags &= ~lt::torrent_flags::auto_managed;
  int id = g_next_id++;
  // 有断点数据则带上，免全量校验。
  {
    std::ifstream in(resume_path(id), std::ios::binary);
    // id 是新分配的，断点文件按 Dart 持久化的 id 对齐需 Dart 先
    // 用 sb_add_magnet 返回值登记；重启后 Dart 按原顺序重加，
    // id 序列一致即可命中。此处仅尝试读取。
    if (in) {
      std::vector<char> buf((std::istreambuf_iterator<char>(in)),
                            std::istreambuf_iterator<char>());
      lt::error_code rec;
      lt::add_torrent_params rp = lt::read_resume_data(
          lt::span<char const>(buf.data(), buf.size()), rec);
      if (!rec && rp.info_hashes == atp.info_hashes) {
        rp.save_path = g_save_dir;
        rp.flags = atp.flags;
        atp = rp;
      }
    }
  }
  lt::torrent_handle h = g_session->add_torrent(std::move(atp), ec);
  if (ec) {
    g_last_error = ec.message();
    return -1;
  }
  Task t;
  t.id = id;
  t.magnet = magnet;
  t.handle = h;
  t.user_paused = true;
  g_tasks[id] = t;
  // 元数据需要联网获取：暂停状态下 libtorrent 仍会取 metadata
  // （paused 只停数据传输）。若个别版本不取，Dart 选文件前 resume
  // 再 pause 的兜底在 Dart 侧。
  h.resume();
  h.pause();
  return id;
}

char* sb_list_json() {
  std::lock_guard<std::mutex> lock(g_mu);
  std::string out = "[";
  bool first = true;
  for (auto& kv : g_tasks) {
    Task& t = kv.second;
    lt::torrent_status st = t.handle.status();
    if (!first) out += ",";
    first = false;
    long long eta = -1;
    if (st.download_payload_rate > 0 &&
        st.total_wanted > st.total_wanted_done) {
      eta = (st.total_wanted - st.total_wanted_done) /
            st.download_payload_rate;
    }
    double ratio = st.all_time_download > 0
                       ? double(st.all_time_upload) / st.all_time_download
                       : 0.0;
    // 先落变量再格式化：避免临时 string 的 c_str() 与可变参数
    // 类型/个数对不齐（MSVC C4477/C4473）。
    const std::string name = json_escape(st.name);
    const char* state = state_name(st, t.user_paused);
    const char* has_metadata = st.has_metadata ? "true" : "false";
    const std::string error =
        json_escape(st.errc ? st.errc.message() : std::string());
    // libtorrent 2.0（deprecated-functions=OFF / ABI 3）已移除
    // torrent_status::seeding_time，替代字段是 seeding_duration
    //（lt::seconds，累计做种秒数，含 resume 恢复）。
    const long long seeding_time =
        static_cast<long long>(st.seeding_duration.count());
    char num[1024];
    std::snprintf(
        num, sizeof(num),
        "{\"id\":%d,\"name\":\"%s\",\"state\":\"%s\",\"progress\":%.6f,"
        "\"size\":%lld,\"downloaded\":%lld,\"dl\":%d,\"ul\":%d,"
        "\"eta\":%lld,\"ratio\":%.4f,\"seeds\":%d,\"peers\":%d,"
        "\"hasMetadata\":%s,\"seedingTime\":%lld,\"error\":\"%s\"}",
        t.id, name.c_str(), state, static_cast<double>(st.progress),
        static_cast<long long>(st.total_wanted),
        static_cast<long long>(st.total_wanted_done),
        static_cast<int>(st.download_payload_rate),
        static_cast<int>(st.upload_payload_rate),
        static_cast<long long>(eta), ratio,
        static_cast<int>(st.num_seeds), static_cast<int>(st.num_peers),
        has_metadata, seeding_time, error.c_str());
    out += num;
  }
  out += "]";
  return dup_cstr(out);
}

char* sb_files_json(int id) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t) return dup_cstr("{\"ready\":false,\"files\":[]}");
  std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
  if (!ti) return dup_cstr("{\"ready\":false,\"files\":[]}");
  const lt::file_storage& fs = ti->files();
  std::vector<std::int64_t> progress;
  t->handle.file_progress(progress);
  std::vector<lt::download_priority_t> prios = t->handle.get_file_priorities();
  std::string out = "{\"ready\":true,\"files\":[";
  for (int i = 0; i < fs.num_files(); ++i) {
    if (i) out += ",";
    lt::file_index_t idx(i);
    std::int64_t size = fs.file_size(idx);
    double p = (i < (int)progress.size() && size > 0)
                   ? double(progress[i]) / double(size)
                   : 0.0;
    int prio = (i < (int)prios.size() && prios[i] != lt::dont_download)
                   ? 1
                   : 0;
    const std::string name = json_escape(fs.file_path(idx));
    char num[1024];
    std::snprintf(num, sizeof(num),
                  "{\"index\":%d,\"name\":\"%s\",\"size\":%lld,"
                  "\"progress\":%.6f,\"priority\":%d}",
                  i, name.c_str(), static_cast<long long>(size), p, prio);
    out += num;
  }
  out += "]}";
  return dup_cstr(out);
}

int sb_set_file_priorities(int id, const char* csv) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t || !csv) return -1;
  std::vector<lt::download_priority_t> prios;
  const char* p = csv;
  while (*p) {
    prios.push_back(*p == '0' ? lt::dont_download
                              : lt::default_priority);
    ++p;
    if (*p == ',') ++p;
  }
  t->handle.prioritize_files(prios);
  return 0;
}

int sb_pause(int id) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t) return -1;
  t->user_paused = true;
  t->handle.pause();
  t->handle.save_resume_data();
  return 0;
}

int sb_resume(int id) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t) return -1;
  t->user_paused = false;
  t->handle.set_flags(lt::torrent_flags::sequential_download);
  t->handle.resume();
  return 0;
}

int sb_remove(int id, int delete_files) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t || !g_session) return -1;
  if (delete_files) {
    g_session->remove_torrent(t->handle, lt::session::delete_files);
  } else {
    t->handle.save_resume_data();
    g_session->remove_torrent(t->handle);
  }
  g_tasks.erase(id);
  if (delete_files) std::remove(resume_path(id).c_str());
  return 0;
}

char* sb_file_path(int id, int file_index) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t) return dup_cstr("");
  std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
  if (!ti || file_index < 0 || file_index >= ti->files().num_files())
    return dup_cstr("");
  std::string rel = ti->files().file_path(lt::file_index_t(file_index));
  return dup_cstr(g_save_dir + "/" + rel);
}

namespace {
// [offset, offset+len) 覆盖的 piece 区间；无元数据返回 false。
bool piece_range(Task* t, int file_index, long long offset, long long len,
                 int& first, int& last) {
  std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
  if (!ti || file_index < 0 || file_index >= ti->files().num_files())
    return false;
  std::int64_t fsize = ti->files().file_size(lt::file_index_t(file_index));
  if (offset < 0) offset = 0;
  if (offset >= fsize) return false;
  if (len <= 0 || offset + len > fsize) len = fsize - offset;
  lt::peer_request head =
      ti->map_file(lt::file_index_t(file_index), offset, 1);
  lt::peer_request tail =
      ti->map_file(lt::file_index_t(file_index), offset + len - 1, 1);
  first = static_cast<int>(head.piece);
  last = static_cast<int>(tail.piece);
  return true;
}
}  // namespace

int sb_prioritize_range(int id, int file_index, long long offset,
                        long long len) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t) return -1;
  int first = 0, last = -1;
  if (!piece_range(t, file_index, offset, len, first, last)) return -1;
  // 上限防一次 seek 把整文件设成 deadline（播放器通常分段请求）。
  const int kMax = 512;
  int count = 0;
  for (int p = first; p <= last && count < kMax; ++p, ++count) {
    lt::piece_index_t piece(p);
    if (!t->handle.have_piece(piece)) {
      t->handle.piece_priority(piece, lt::top_priority);
      t->handle.set_piece_deadline(piece, count * 250);
    }
  }
  return count;
}

int sb_range_complete(int id, int file_index, long long offset,
                      long long len) {
  std::lock_guard<std::mutex> lock(g_mu);
  Task* t = find_task(id);
  if (!t) return -1;
  int first = 0, last = -1;
  if (!piece_range(t, file_index, offset, len, first, last)) return -1;
  for (int p = first; p <= last; ++p) {
    if (!t->handle.have_piece(lt::piece_index_t(p))) return 0;
  }
  return 1;
}

void sb_save_resume_all() {
  std::lock_guard<std::mutex> lock(g_mu);
  for (auto& kv : g_tasks) kv.second.handle.save_resume_data();
}

void sb_free(char* p) { std::free(p); }

}  // extern "C"
