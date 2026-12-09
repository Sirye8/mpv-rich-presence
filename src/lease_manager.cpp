// This file is part of mpv-rich-presence.
// Copyright (c) 2026 Alden Wu.
// Copyright (c) 2026 Youssef M. (Sirye8).
//
// mpv-rich-presence is free software: you can redistribute it and/or modify it
// under the terms of the GNU Affero General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//
// mpv-rich-presence is distributed in the hope that it will be useful, but
// WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License
// for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with mpv-rich-presence. If not, see <https://www.gnu.org/licenses/>.

#include "mpv_rich_presence/lease_manager.hpp"

#include <chrono>
#include <format>
#include <fstream>
#include <mutex>
#include <system_error>
#ifndef _WIN32
#include <sys/stat.h>
#endif

namespace chrono = std::chrono;

#if defined(_WIN32)
ipc_mutex_guard::ipc_mutex_guard(const std::string& mutex_name)
{
    std::wstring wname(mutex_name.begin(), mutex_name.end());
    m_handle = CreateMutexW(NULL, FALSE, wname.c_str());
    if (m_handle)
    {
        DWORD res = WaitForSingleObject(m_handle, 3000);
        m_locked = (res == WAIT_OBJECT_0 || res == WAIT_ABANDONED);
    }
}

ipc_mutex_guard::~ipc_mutex_guard()
{
    if (m_locked && m_handle)
        ReleaseMutex(m_handle);
    if (m_handle)
        CloseHandle(m_handle);
}
#else
std::mutex g_process_lease_mutex;

ipc_mutex_guard::ipc_mutex_guard(const std::string& mutex_name)
    : m_thread_lock(g_process_lease_mutex)
{
    auto lock_dir = get_default_lock_directory();
    if (lock_dir.empty()) return;
    auto lock_path = lock_dir / ".lease.lock";
    m_fd = open(lock_path.c_str(), O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (m_fd >= 0)
    {
        struct flock fl {};
        fl.l_type = F_WRLCK;
        fl.l_whence = SEEK_SET;
        if (fcntl(m_fd, F_SETLKW, &fl) == 0)
            m_locked = true;
    }

    if (!m_locked)
    {
        if (m_fd >= 0)
        {
            close(m_fd);
            m_fd = -1;
        }
        if (m_thread_lock.owns_lock())
            m_thread_lock.unlock();
    }
}

ipc_mutex_guard::~ipc_mutex_guard()
{
    if (m_locked && m_fd >= 0)
    {
        struct flock fl {};
        fl.l_type = F_UNLCK;
        fl.l_whence = SEEK_SET;
        fcntl(m_fd, F_SETLK, &fl);
    }
    if (m_fd >= 0)
    {
        close(m_fd);
        m_fd = -1;
    }
}
#endif

fs::path get_default_lock_directory()
{
    std::error_code ec;
    auto dir = fs::temp_directory_path(ec);
    if (ec)
    {
#if defined(_WIN32)
        dir = fs::path("C:/Temp");
#else
        dir = fs::path("/tmp");
#endif
    }
#if defined(_WIN32)
    dir /= "mpv-rich-presence";
    fs::create_directories(dir, ec);
    if (ec) return {};
#else
    dir /= std::format("mpv-rich-presence-{}", geteuid());
    if (mkdir(dir.c_str(), 0700) < 0 && errno != EEXIST) return {};
    struct stat info {};
    if (lstat(dir.c_str(), &info) < 0 || !S_ISDIR(info.st_mode) ||
        info.st_uid != geteuid() || (info.st_mode & 0077) != 0) return {};
#endif
    return dir;
}

fs::path get_default_lock_file_path()
{
    auto dir = get_default_lock_directory();
    return dir.empty() ? fs::path{} : dir / "mpv-rpc-active.lock";
}

bool write_lease_record_locked(const fs::path& lock_path, const std::string& instance_id, int64_t timestamp_ms)
{
    auto tmp_path = lock_path.parent_path() / std::format("mpv-rpc-active.{}.tmp", instance_id);
    std::error_code ec;

    try
    {
        {
            std::ofstream out;
            out.exceptions(std::ios::failbit | std::ios::badbit);
            out.open(tmp_path, std::ios::binary | std::ios::trunc);
            out << instance_id << '\n' << timestamp_ms << '\n';
            out.flush();
            out.close();
        }

        fs::rename(tmp_path, lock_path, ec);
        if (ec)
        {
            // Direct write fallback within the held interprocess lock
            std::ofstream out;
            out.exceptions(std::ios::failbit | std::ios::badbit);
            out.open(lock_path, std::ios::binary | std::ios::trunc);
            out << instance_id << '\n' << timestamp_ms << '\n';
            out.flush();
            out.close();
            fs::remove(tmp_path, ec);
        }
        return true;
    }
    catch (...)
    {
        fs::remove(tmp_path, ec);
        return false;
    }
}

namespace
{
    struct lease_record
    {
        std::string id;
        int64_t time_ms = 0;
    };

    // Reads the lease file: the owner's instance ID, then the time of its last renewal in milliseconds.
    lease_record read_lease(const fs::path& lock_path)
    {
        lease_record record;
        std::ifstream f(lock_path);
        if (std::getline(f, record.id))
        {
            std::string time_str;
            if (std::getline(f, time_str))
            {
                try { record.time_ms = std::stoll(time_str); } catch (...) { record.time_ms = 0; }
            }
        }
        while (!record.id.empty() && (record.id.back() == '\r' || record.id.back() == '\n' || record.id.back() == ' '))
            record.id.pop_back();
        return record;
    }

    // The lease is ours, or nobody holds it: missing, malformed or expired records are free to take.
    bool lease_free_for(const std::string& instance_id, const lease_record& record, int64_t now_ms, int64_t lease_timeout_ms)
    {
        return record.id == instance_id || record.id.empty() || record.time_ms <= 0
            || now_ms - record.time_ms > lease_timeout_ms;
    }

    int64_t now_ms()
    {
        return chrono::duration_cast<chrono::milliseconds>(chrono::system_clock::now().time_since_epoch()).count();
    }
}

bool claim_active_instance(const std::string& instance_id, const fs::path& lock_path)
{
    try
    {
        ipc_mutex_guard guard;
        if (!guard.is_locked())
            return false;

        return write_lease_record_locked(lock_path, instance_id, now_ms());
    }
    catch (...)
    {
        return false;
    }
}

bool acquire_or_renew_active_instance(const std::string& instance_id,
    const fs::path& lock_path,
    int64_t lease_timeout_ms)
{
    try
    {
        ipc_mutex_guard guard;
        if (!guard.is_locked())
            return false;
        const auto now = now_ms();
        if (fs::exists(lock_path) && !lease_free_for(instance_id, read_lease(lock_path), now, lease_timeout_ms))
            return false;
        return write_lease_record_locked(lock_path, instance_id, now);
    }
    catch (...)
    {
        return false;
    }
}

bool is_active_instance(const std::string& instance_id,
    const fs::path& lock_path,
    int64_t lease_timeout_ms)
{
    try
    {
        ipc_mutex_guard guard;
        if (!guard.is_locked())
            return false;
        return !fs::exists(lock_path) || lease_free_for(instance_id, read_lease(lock_path), now_ms(), lease_timeout_ms);
    }
    catch (...)
    {
        return false;
    }
}

void release_active_instance(const std::string& instance_id, const fs::path& lock_path)
{
    try
    {
        ipc_mutex_guard guard;
        if (!guard.is_locked())
            return;
        if (fs::exists(lock_path) && read_lease(lock_path).id == instance_id)
        {
            std::error_code ec;
            fs::remove(lock_path, ec);
        }
    }
    catch (...)
    {
    }
}
