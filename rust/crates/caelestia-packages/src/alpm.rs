//! Minimal lazy `dlopen("libalpm.so")` FFI wrapper matching `pyalpm` usage.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::ptr;

pub const PKG_REASON_EXPLICIT: i32 = 0;

#[repr(C)]
struct AlpmList {
    data: *mut c_void,
    prev: *mut AlpmList,
    next: *mut AlpmList,
}

#[repr(C)]
struct AlpmFile {
    name: *const c_char,
    size: libc::off_t,
    mode: libc::mode_t,
}

#[repr(C)]
struct AlpmFileList {
    count: usize,
    files: *const AlpmFile,
}

#[repr(C)]
struct AlpmDepend {
    _opaque: [u8; 0],
}

pub enum AlpmHandleRaw {}
pub enum AlpmDbRaw {}
pub enum AlpmPkgRaw {}

struct DynLib(*mut c_void);

impl Drop for DynLib {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was opened via `libc::dlopen` and has not yet been closed.
            unsafe {
                libc::dlclose(self.0);
            }
        }
    }
}

struct Api {
    _lib: DynLib,
    initialize: unsafe extern "C" fn(*const c_char, *const c_char, *mut c_int) -> *mut AlpmHandleRaw,
    release: unsafe extern "C" fn(*mut AlpmHandleRaw) -> c_int,
    get_localdb: unsafe extern "C" fn(*mut AlpmHandleRaw) -> *mut AlpmDbRaw,
    register_syncdb: unsafe extern "C" fn(*mut AlpmHandleRaw, *const c_char, c_int) -> *mut AlpmDbRaw,
    get_syncdbs: unsafe extern "C" fn(*mut AlpmHandleRaw) -> *mut AlpmList,
    db_get_name: unsafe extern "C" fn(*const AlpmDbRaw) -> *const c_char,
    db_get_pkg: unsafe extern "C" fn(*mut AlpmDbRaw, *const c_char) -> *mut AlpmPkgRaw,
    db_get_pkgcache: unsafe extern "C" fn(*mut AlpmDbRaw) -> *mut AlpmList,
    db_search: unsafe extern "C" fn(*mut AlpmDbRaw, *const AlpmList, *mut *mut AlpmList) -> c_int,
    pkg_get_name: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *const c_char,
    pkg_get_version: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *const c_char,
    pkg_get_desc: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *const c_char,
    pkg_get_url: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *const c_char,
    pkg_get_packager: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *const c_char,
    pkg_get_builddate: unsafe extern "C" fn(*mut AlpmPkgRaw) -> i64,
    pkg_get_installdate: unsafe extern "C" fn(*mut AlpmPkgRaw) -> i64,
    pkg_get_size: unsafe extern "C" fn(*mut AlpmPkgRaw) -> libc::off_t,
    pkg_get_isize: unsafe extern "C" fn(*mut AlpmPkgRaw) -> libc::off_t,
    pkg_get_reason: unsafe extern "C" fn(*mut AlpmPkgRaw) -> c_int,
    pkg_get_licenses: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *mut AlpmList,
    pkg_get_depends: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *mut AlpmList,
    pkg_get_optdepends: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *mut AlpmList,
    pkg_get_files: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *mut AlpmFileList,
    pkg_get_db: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *mut AlpmDbRaw,
    pkg_compute_requiredby: unsafe extern "C" fn(*mut AlpmPkgRaw) -> *mut AlpmList,
    pkg_vercmp: unsafe extern "C" fn(*const c_char, *const c_char) -> c_int,
    dep_compute_string: unsafe extern "C" fn(*const AlpmDepend) -> *mut c_char,
    list_add: unsafe extern "C" fn(*mut AlpmList, *mut c_void) -> *mut AlpmList,
    list_free: unsafe extern "C" fn(*mut AlpmList),
}

/// # Safety
///
/// `T` must match the C ABI function pointer type of `name`, and `lib` must remain live.
unsafe fn load_sym<T>(lib: &DynLib, name: &[u8]) -> Result<T, String> {
    let cname = CStr::from_bytes_with_nul(name).map_err(|e| e.to_string())?;
    // SAFETY: `lib.0` is a live `dlopen` handle and `cname` is NUL-terminated.
    let ptr = unsafe { libc::dlsym(lib.0, cname.as_ptr()) };
    if ptr.is_null() {
        return Err(format!("missing symbol {}", cname.to_string_lossy()));
    }
    // SAFETY: Caller guarantees `T` matches the resolved symbol signature.
    Ok(unsafe { std::mem::transmute_copy(&ptr) })
}

impl Api {
    fn open() -> Result<Self, String> {
        let mut raw_lib: *mut c_void = ptr::null_mut();
        for so in ["libalpm.so", "libalpm.so.16", "libalpm.so.15", "libalpm.so.14"] {
            let cso = CString::new(so).expect("static");
            // SAFETY: `cso` is NUL-terminated; `RTLD_LAZY` needs no other preconditions.
            let h = unsafe { libc::dlopen(cso.as_ptr(), libc::RTLD_LAZY) };
            if !h.is_null() {
                raw_lib = h;
                break;
            }
        }
        if raw_lib.is_null() {
            return Err("failed to load libalpm.so".to_string());
        }
        let lib = DynLib(raw_lib);
        // SAFETY: Every symbol name and extern "C" type matches `/usr/include/alpm.h`.
        unsafe {
            Ok(Self {
                initialize: load_sym(&lib, b"alpm_initialize\0")?,
                release: load_sym(&lib, b"alpm_release\0")?,
                get_localdb: load_sym(&lib, b"alpm_get_localdb\0")?,
                register_syncdb: load_sym(&lib, b"alpm_register_syncdb\0")?,
                get_syncdbs: load_sym(&lib, b"alpm_get_syncdbs\0")?,
                db_get_name: load_sym(&lib, b"alpm_db_get_name\0")?,
                db_get_pkg: load_sym(&lib, b"alpm_db_get_pkg\0")?,
                db_get_pkgcache: load_sym(&lib, b"alpm_db_get_pkgcache\0")?,
                db_search: load_sym(&lib, b"alpm_db_search\0")?,
                pkg_get_name: load_sym(&lib, b"alpm_pkg_get_name\0")?,
                pkg_get_version: load_sym(&lib, b"alpm_pkg_get_version\0")?,
                pkg_get_desc: load_sym(&lib, b"alpm_pkg_get_desc\0")?,
                pkg_get_url: load_sym(&lib, b"alpm_pkg_get_url\0")?,
                pkg_get_packager: load_sym(&lib, b"alpm_pkg_get_packager\0")?,
                pkg_get_builddate: load_sym(&lib, b"alpm_pkg_get_builddate\0")?,
                pkg_get_installdate: load_sym(&lib, b"alpm_pkg_get_installdate\0")?,
                pkg_get_size: load_sym(&lib, b"alpm_pkg_get_size\0")?,
                pkg_get_isize: load_sym(&lib, b"alpm_pkg_get_isize\0")?,
                pkg_get_reason: load_sym(&lib, b"alpm_pkg_get_reason\0")?,
                pkg_get_licenses: load_sym(&lib, b"alpm_pkg_get_licenses\0")?,
                pkg_get_depends: load_sym(&lib, b"alpm_pkg_get_depends\0")?,
                pkg_get_optdepends: load_sym(&lib, b"alpm_pkg_get_optdepends\0")?,
                pkg_get_files: load_sym(&lib, b"alpm_pkg_get_files\0")?,
                pkg_get_db: load_sym(&lib, b"alpm_pkg_get_db\0")?,
                pkg_compute_requiredby: load_sym(&lib, b"alpm_pkg_compute_requiredby\0")?,
                pkg_vercmp: load_sym(&lib, b"alpm_pkg_vercmp\0")?,
                dep_compute_string: load_sym(&lib, b"alpm_dep_compute_string\0")?,
                list_add: load_sym(&lib, b"alpm_list_add\0")?,
                list_free: load_sym(&lib, b"alpm_list_free\0")?,
                _lib: lib,
            })
        }
    }
}

pub struct Alpm {
    // Field order guarantees `Alpm::drop` releases `handle` before `api` drops `DynLib`.
    handle: *mut AlpmHandleRaw,
    api: Api,
}

impl Drop for Alpm {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            // SAFETY: `self.handle` is valid and `_lib` (`self.api`) is still live until after `Drop`.
            unsafe {
                (self.api.release)(self.handle);
            }
            self.handle = ptr::null_mut();
        }
    }
}

/// # Safety
///
/// If non-null, `p` must point to a valid NUL-terminated C string alive for this call.
unsafe fn cstr_to_string(p: *const c_char) -> String {
    if p.is_null() {
        String::new()
    } else {
        // SAFETY: Caller guarantees `p` is non-null and NUL-terminated.
        unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
    }
}

impl Alpm {
    pub fn open(dbpath: &str, repos: &[String]) -> Result<Self, String> {
        let api = Api::open()?;
        let root = CString::new("/").expect("static");
        let cdb = CString::new(dbpath).map_err(|e| e.to_string())?;
        let mut err: c_int = 0;
        // SAFETY: `root` and `cdb` are NUL-terminated and `err` is valid stack storage.
        let handle = unsafe { (api.initialize)(root.as_ptr(), cdb.as_ptr(), &mut err) };
        if handle.is_null() {
            return Err(format!("alpm_initialize failed ({err})"));
        }
        for r in repos {
            if let Ok(cr) = CString::new(r.as_str()) {
                // SAFETY: `handle` is initialized and `cr` is NUL-terminated.
                unsafe { (api.register_syncdb)(handle, cr.as_ptr(), 0) };
            }
        }
        Ok(Self { handle, api })
    }

    pub fn local_db(&self) -> *mut AlpmDbRaw {
        // SAFETY: `self.handle` is live for `&self`.
        unsafe { (self.api.get_localdb)(self.handle) }
    }

    pub fn sync_dbs(&self) -> Vec<*mut AlpmDbRaw> {
        let mut out = Vec::new();
        // SAFETY: `self.handle` is live and returned list is owned internally by libalpm.
        let mut cur = unsafe { (self.api.get_syncdbs)(self.handle) };
        while !cur.is_null() {
            // SAFETY: `cur` is a non-null node in libalpm's doubly-linked list.
            let (db, next) = unsafe { ((*cur).data as *mut AlpmDbRaw, (*cur).next) };
            if !db.is_null() {
                out.push(db);
            }
            cur = next;
        }
        out
    }

    pub fn db_name(&self, db: *mut AlpmDbRaw) -> String {
        if db.is_null() {
            return String::new();
        }
        // SAFETY: `db` is a valid libalpm DB pointer alive for `&self`.
        unsafe { cstr_to_string((self.api.db_get_name)(db)) }
    }

    pub fn db_get_pkg(&self, db: *mut AlpmDbRaw, name: &str) -> Option<*mut AlpmPkgRaw> {
        if db.is_null() {
            return None;
        }
        let cname = CString::new(name).ok()?;
        // SAFETY: `db` and `cname` are valid for the call.
        let pkg = unsafe { (self.api.db_get_pkg)(db, cname.as_ptr()) };
        if pkg.is_null() { None } else { Some(pkg) }
    }

    pub fn sync_pkg(&self, name: &str) -> Option<*mut AlpmPkgRaw> {
        for db in self.sync_dbs() {
            if let Some(p) = self.db_get_pkg(db, name) {
                return Some(p);
            }
        }
        None
    }

    pub fn local_pkg(&self, name: &str) -> Option<*mut AlpmPkgRaw> {
        self.db_get_pkg(self.local_db(), name)
    }

    pub fn db_pkgcache(&self, db: *mut AlpmDbRaw) -> Vec<*mut AlpmPkgRaw> {
        let mut out = Vec::new();
        if db.is_null() {
            return out;
        }
        // SAFETY: `db` is valid for `&self` and pkgcache nodes belong to `db`.
        let mut cur = unsafe { (self.api.db_get_pkgcache)(db) };
        while !cur.is_null() {
            // SAFETY: `cur` is a non-null node in libalpm's list.
            let (p, next) = unsafe { ((*cur).data as *mut AlpmPkgRaw, (*cur).next) };
            if !p.is_null() {
                out.push(p);
            }
            cur = next;
        }
        out
    }

    pub fn db_search(&self, db: *mut AlpmDbRaw, escaped_words: &[String]) -> Vec<*mut AlpmPkgRaw> {
        let mut out = Vec::new();
        if db.is_null() || escaped_words.is_empty() {
            return out;
        }
        let cwords: Vec<CString> = escaped_words
            .iter()
            .filter_map(|w| CString::new(w.as_str()).ok())
            .collect();
        let mut needles: *mut AlpmList = ptr::null_mut();
        for cw in &cwords {
            // SAFETY: `cw` outlives `alpm_db_search` and `list_free(needles)`.
            needles = unsafe { (self.api.list_add)(needles, cw.as_ptr() as *mut c_void) };
        }
        let mut ret: *mut AlpmList = ptr::null_mut();
        // SAFETY: `db` and `needles` are valid and `ret` starts null per alpm.h contract.
        let rc = unsafe { (self.api.db_search)(db, needles, &mut ret) };
        // SAFETY: `needles` only holds borrows of `cwords`; freeing list nodes leaves `cwords` intact.
        unsafe { (self.api.list_free)(needles) };
        if rc == 0 {
            let mut cur = ret;
            while !cur.is_null() {
                // SAFETY: `cur` is a valid node in `ret`.
                let (p, next) = unsafe { ((*cur).data as *mut AlpmPkgRaw, (*cur).next) };
                if !p.is_null() {
                    out.push(p);
                }
                cur = next;
            }
        }
        if !ret.is_null() {
            // SAFETY: Caller must free the list nodes of `ret` (not the `alpm_pkg_t*` data).
            unsafe { (self.api.list_free)(ret) };
        }
        out
    }

    pub fn pkg_name(&self, pkg: *mut AlpmPkgRaw) -> String {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { cstr_to_string((self.api.pkg_get_name)(pkg)) }
    }

    pub fn pkg_version(&self, pkg: *mut AlpmPkgRaw) -> String {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { cstr_to_string((self.api.pkg_get_version)(pkg)) }
    }

    pub fn pkg_desc(&self, pkg: *mut AlpmPkgRaw) -> String {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { cstr_to_string((self.api.pkg_get_desc)(pkg)) }
    }

    pub fn pkg_url(&self, pkg: *mut AlpmPkgRaw) -> String {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { cstr_to_string((self.api.pkg_get_url)(pkg)) }
    }

    pub fn pkg_packager(&self, pkg: *mut AlpmPkgRaw) -> String {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { cstr_to_string((self.api.pkg_get_packager)(pkg)) }
    }

    pub fn pkg_builddate(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { (self.api.pkg_get_builddate)(pkg) }
    }

    pub fn pkg_installdate(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { (self.api.pkg_get_installdate)(pkg) }
    }

    pub fn pkg_size(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { (self.api.pkg_get_size)(pkg) }
    }

    pub fn pkg_isize(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { (self.api.pkg_get_isize)(pkg) }
    }

    pub fn pkg_reason(&self, pkg: *mut AlpmPkgRaw) -> i32 {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        unsafe { (self.api.pkg_get_reason)(pkg) }
    }

    pub fn pkg_db_name(&self, pkg: *mut AlpmPkgRaw) -> String {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        let db = unsafe { (self.api.pkg_get_db)(pkg) };
        self.db_name(db)
    }

    pub fn pkg_licenses(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let mut out = Vec::new();
        // SAFETY: Returned list and internal `const char*` strings belong to `pkg`.
        let mut cur = unsafe { (self.api.pkg_get_licenses)(pkg) };
        while !cur.is_null() {
            // SAFETY: `cur` is a valid list node.
            let (p, next) = unsafe { ((*cur).data as *const c_char, (*cur).next) };
            if !p.is_null() {
                // SAFETY: `p` is an internal NUL-terminated license string alive for `&self`.
                out.push(unsafe { cstr_to_string(p) });
            }
            cur = next;
        }
        out
    }

    fn pkg_dep_list(&self, mut cur: *mut AlpmList) -> Vec<String> {
        let mut out = Vec::new();
        while !cur.is_null() {
            // SAFETY: `cur` is a valid list node whose `data` is `*const AlpmDepend`.
            let (dep, next) = unsafe { ((*cur).data as *const AlpmDepend, (*cur).next) };
            if !dep.is_null() {
                // SAFETY: `alpm_dep_compute_string` allocates a NUL-terminated string owned by caller.
                let s = unsafe { (self.api.dep_compute_string)(dep) };
                if !s.is_null() {
                    // SAFETY: `s` is valid and freed immediately below with `libc::free`.
                    out.push(unsafe { cstr_to_string(s) });
                    // SAFETY: `s` was allocated by libalpm's libc allocator.
                    unsafe { libc::free(s as *mut c_void) };
                }
            }
            cur = next;
        }
        out
    }

    pub fn pkg_depends(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        let list = unsafe { (self.api.pkg_get_depends)(pkg) };
        self.pkg_dep_list(list)
    }

    pub fn pkg_optdepends(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        // SAFETY: `pkg` is a valid package pointer tied to `&self`.
        let list = unsafe { (self.api.pkg_get_optdepends)(pkg) };
        self.pkg_dep_list(list)
    }

    pub fn pkg_requiredby(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let mut out = Vec::new();
        // SAFETY: `pkg` is valid and returned list + strings are heap-allocated for caller to free.
        let list = unsafe { (self.api.pkg_compute_requiredby)(pkg) };
        let mut cur = list;
        while !cur.is_null() {
            // SAFETY: `cur` is a valid list node in `list`.
            let (s, next) = unsafe { ((*cur).data as *mut c_char, (*cur).next) };
            if !s.is_null() {
                // SAFETY: `s` is NUL-terminated and freed immediately via `libc::free`.
                out.push(unsafe { cstr_to_string(s) });
                // SAFETY: `s` was allocated by `alpm_pkg_compute_requiredby`.
                unsafe { libc::free(s as *mut c_void) };
            }
            cur = next;
        }
        if !list.is_null() {
            // SAFETY: Free list nodes after freeing each element string above.
            unsafe { (self.api.list_free)(list) };
        }
        out
    }

    pub fn pkg_desktop_ids(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let mut ids = std::collections::BTreeSet::new();
        // SAFETY: `pkg` is valid; returned `AlpmFileList*` belongs to `pkg`.
        let fl = unsafe { (self.api.pkg_get_files)(pkg) };
        if fl.is_null() {
            return Vec::new();
        }
        // SAFETY: `fl` is non-null and points to a valid `alpm_filelist_t`.
        let (count, files_ptr) = unsafe { ((*fl).count, (*fl).files) };
        if count == 0 || files_ptr.is_null() {
            return Vec::new();
        }
        // SAFETY: `files_ptr` points to `count` valid contiguous `AlpmFile` entries owned by `pkg`.
        let files = unsafe { std::slice::from_raw_parts(files_ptr, count) };
        for entry in files {
            if entry.name.is_null() {
                continue;
            }
            // SAFETY: `entry.name` is a non-null C string inside libalpm's filelist.
            let path = unsafe { CStr::from_ptr(entry.name) }.to_string_lossy();
            if path.starts_with("usr/share/applications/")
                && let Some(stripped) = path.strip_suffix(".desktop")
                && let Some(base) = stripped.rsplit('/').next()
            {
                ids.insert(base.to_string());
            }
        }
        ids.into_iter().collect()
    }

    pub fn vercmp(&self, a: &str, b: &str) -> i32 {
        let Ok(ca) = CString::new(a) else { return 0 };
        let Ok(cb) = CString::new(b) else { return 0 };
        // SAFETY: `ca` and `cb` are NUL-terminated and `alpm_pkg_vercmp` only reads them.
        unsafe { (self.api.pkg_vercmp)(ca.as_ptr(), cb.as_ptr()) }
    }
}
