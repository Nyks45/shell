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

struct Api {
    _lib: *mut c_void,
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

unsafe fn load_sym<T>(lib: *mut c_void, name: &[u8]) -> Result<T, String> {
    let cname = CStr::from_bytes_with_nul(name).map_err(|e| e.to_string())?;
    let ptr = unsafe { libc::dlsym(lib, cname.as_ptr()) };
    if ptr.is_null() {
        return Err(format!("missing symbol {}", cname.to_string_lossy()));
    }
    Ok(unsafe { std::mem::transmute_copy(&ptr) })
}

impl Api {
    fn open() -> Result<Self, String> {
        let mut lib: *mut c_void = ptr::null_mut();
        for so in ["libalpm.so", "libalpm.so.16", "libalpm.so.15", "libalpm.so.14"] {
            let cso = CString::new(so).expect("static");
            let h = unsafe { libc::dlopen(cso.as_ptr(), libc::RTLD_LAZY) };
            if !h.is_null() {
                lib = h;
                break;
            }
        }
        if lib.is_null() {
            return Err("failed to load libalpm.so".to_string());
        }
        unsafe {
            Ok(Self {
                _lib: lib,
                initialize: load_sym(lib, b"alpm_initialize\0")?,
                release: load_sym(lib, b"alpm_release\0")?,
                get_localdb: load_sym(lib, b"alpm_get_localdb\0")?,
                register_syncdb: load_sym(lib, b"alpm_register_syncdb\0")?,
                get_syncdbs: load_sym(lib, b"alpm_get_syncdbs\0")?,
                db_get_name: load_sym(lib, b"alpm_db_get_name\0")?,
                db_get_pkg: load_sym(lib, b"alpm_db_get_pkg\0")?,
                db_get_pkgcache: load_sym(lib, b"alpm_db_get_pkgcache\0")?,
                db_search: load_sym(lib, b"alpm_db_search\0")?,
                pkg_get_name: load_sym(lib, b"alpm_pkg_get_name\0")?,
                pkg_get_version: load_sym(lib, b"alpm_pkg_get_version\0")?,
                pkg_get_desc: load_sym(lib, b"alpm_pkg_get_desc\0")?,
                pkg_get_url: load_sym(lib, b"alpm_pkg_get_url\0")?,
                pkg_get_packager: load_sym(lib, b"alpm_pkg_get_packager\0")?,
                pkg_get_builddate: load_sym(lib, b"alpm_pkg_get_builddate\0")?,
                pkg_get_installdate: load_sym(lib, b"alpm_pkg_get_installdate\0")?,
                pkg_get_size: load_sym(lib, b"alpm_pkg_get_size\0")?,
                pkg_get_isize: load_sym(lib, b"alpm_pkg_get_isize\0")?,
                pkg_get_reason: load_sym(lib, b"alpm_pkg_get_reason\0")?,
                pkg_get_licenses: load_sym(lib, b"alpm_pkg_get_licenses\0")?,
                pkg_get_depends: load_sym(lib, b"alpm_pkg_get_depends\0")?,
                pkg_get_optdepends: load_sym(lib, b"alpm_pkg_get_optdepends\0")?,
                pkg_get_files: load_sym(lib, b"alpm_pkg_get_files\0")?,
                pkg_get_db: load_sym(lib, b"alpm_pkg_get_db\0")?,
                pkg_compute_requiredby: load_sym(lib, b"alpm_pkg_compute_requiredby\0")?,
                pkg_vercmp: load_sym(lib, b"alpm_pkg_vercmp\0")?,
                dep_compute_string: load_sym(lib, b"alpm_dep_compute_string\0")?,
                list_add: load_sym(lib, b"alpm_list_add\0")?,
                list_free: load_sym(lib, b"alpm_list_free\0")?,
            })
        }
    }
}

pub struct Alpm {
    api: Api,
    handle: *mut AlpmHandleRaw,
}

impl Drop for Alpm {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                (self.api.release)(self.handle);
            }
            self.handle = ptr::null_mut();
        }
        unsafe {
            libc::dlclose(self.api._lib);
        }
    }
}

unsafe fn cstr_to_string(p: *const c_char) -> String {
    if p.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
    }
}

impl Alpm {
    pub fn open(dbpath: &str, repos: &[String]) -> Result<Self, String> {
        let api = Api::open()?;
        let root = CString::new("/").expect("static");
        let cdb = CString::new(dbpath).map_err(|e| e.to_string())?;
        let mut err: c_int = 0;
        let handle = unsafe { (api.initialize)(root.as_ptr(), cdb.as_ptr(), &mut err) };
        if handle.is_null() {
            unsafe { libc::dlclose(api._lib) };
            return Err(format!("alpm_initialize failed ({err})"));
        }
        for r in repos {
            if let Ok(cr) = CString::new(r.as_str()) {
                unsafe { (api.register_syncdb)(handle, cr.as_ptr(), 0) };
            }
        }
        Ok(Self { api, handle })
    }

    pub fn local_db(&self) -> *mut AlpmDbRaw {
        unsafe { (self.api.get_localdb)(self.handle) }
    }

    pub fn sync_dbs(&self) -> Vec<*mut AlpmDbRaw> {
        let mut out = Vec::new();
        let mut cur = unsafe { (self.api.get_syncdbs)(self.handle) };
        while !cur.is_null() {
            let db = unsafe { (*cur).data as *mut AlpmDbRaw };
            if !db.is_null() {
                out.push(db);
            }
            cur = unsafe { (*cur).next };
        }
        out
    }

    pub fn db_name(&self, db: *mut AlpmDbRaw) -> String {
        if db.is_null() {
            return String::new();
        }
        unsafe { cstr_to_string((self.api.db_get_name)(db)) }
    }

    pub fn db_get_pkg(&self, db: *mut AlpmDbRaw, name: &str) -> Option<*mut AlpmPkgRaw> {
        if db.is_null() {
            return None;
        }
        let cname = CString::new(name).ok()?;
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
        let mut cur = unsafe { (self.api.db_get_pkgcache)(db) };
        while !cur.is_null() {
            let p = unsafe { (*cur).data as *mut AlpmPkgRaw };
            if !p.is_null() {
                out.push(p);
            }
            cur = unsafe { (*cur).next };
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
            needles = unsafe { (self.api.list_add)(needles, cw.as_ptr() as *mut c_void) };
        }
        let mut ret: *mut AlpmList = ptr::null_mut();
        let rc = unsafe { (self.api.db_search)(db, needles, &mut ret) };
        unsafe { (self.api.list_free)(needles) };
        if rc == 0 {
            let mut cur = ret;
            while !cur.is_null() {
                let p = unsafe { (*cur).data as *mut AlpmPkgRaw };
                if !p.is_null() {
                    out.push(p);
                }
                cur = unsafe { (*cur).next };
            }
        }
        if !ret.is_null() {
            unsafe { (self.api.list_free)(ret) };
        }
        out
    }

    pub fn pkg_name(&self, pkg: *mut AlpmPkgRaw) -> String {
        unsafe { cstr_to_string((self.api.pkg_get_name)(pkg)) }
    }

    pub fn pkg_version(&self, pkg: *mut AlpmPkgRaw) -> String {
        unsafe { cstr_to_string((self.api.pkg_get_version)(pkg)) }
    }

    pub fn pkg_desc(&self, pkg: *mut AlpmPkgRaw) -> String {
        unsafe { cstr_to_string((self.api.pkg_get_desc)(pkg)) }
    }

    pub fn pkg_url(&self, pkg: *mut AlpmPkgRaw) -> String {
        unsafe { cstr_to_string((self.api.pkg_get_url)(pkg)) }
    }

    pub fn pkg_packager(&self, pkg: *mut AlpmPkgRaw) -> String {
        unsafe { cstr_to_string((self.api.pkg_get_packager)(pkg)) }
    }

    pub fn pkg_builddate(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        unsafe { (self.api.pkg_get_builddate)(pkg) }
    }

    pub fn pkg_installdate(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        unsafe { (self.api.pkg_get_installdate)(pkg) }
    }

    pub fn pkg_size(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        unsafe { (self.api.pkg_get_size)(pkg) as i64 }
    }

    pub fn pkg_isize(&self, pkg: *mut AlpmPkgRaw) -> i64 {
        unsafe { (self.api.pkg_get_isize)(pkg) as i64 }
    }

    pub fn pkg_reason(&self, pkg: *mut AlpmPkgRaw) -> i32 {
        unsafe { (self.api.pkg_get_reason)(pkg) }
    }

    pub fn pkg_db_name(&self, pkg: *mut AlpmPkgRaw) -> String {
        let db = unsafe { (self.api.pkg_get_db)(pkg) };
        self.db_name(db)
    }

    pub fn pkg_licenses(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let mut out = Vec::new();
        let mut cur = unsafe { (self.api.pkg_get_licenses)(pkg) };
        while !cur.is_null() {
            let p = unsafe { (*cur).data as *const c_char };
            if !p.is_null() {
                out.push(unsafe { cstr_to_string(p) });
            }
            cur = unsafe { (*cur).next };
        }
        out
    }

    fn pkg_dep_list(&self, mut cur: *mut AlpmList) -> Vec<String> {
        let mut out = Vec::new();
        while !cur.is_null() {
            let dep = unsafe { (*cur).data as *const AlpmDepend };
            if !dep.is_null() {
                let s = unsafe { (self.api.dep_compute_string)(dep) };
                if !s.is_null() {
                    out.push(unsafe { cstr_to_string(s) });
                    unsafe { libc::free(s as *mut c_void) };
                }
            }
            cur = unsafe { (*cur).next };
        }
        out
    }

    pub fn pkg_depends(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let list = unsafe { (self.api.pkg_get_depends)(pkg) };
        self.pkg_dep_list(list)
    }

    pub fn pkg_optdepends(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let list = unsafe { (self.api.pkg_get_optdepends)(pkg) };
        self.pkg_dep_list(list)
    }

    pub fn pkg_requiredby(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let mut out = Vec::new();
        let list = unsafe { (self.api.pkg_compute_requiredby)(pkg) };
        let mut cur = list;
        while !cur.is_null() {
            let s = unsafe { (*cur).data as *mut c_char };
            if !s.is_null() {
                out.push(unsafe { cstr_to_string(s) });
                unsafe { libc::free(s as *mut c_void) };
            }
            cur = unsafe { (*cur).next };
        }
        if !list.is_null() {
            unsafe { (self.api.list_free)(list) };
        }
        out
    }

    pub fn pkg_desktop_ids(&self, pkg: *mut AlpmPkgRaw) -> Vec<String> {
        let mut ids = std::collections::BTreeSet::new();
        let fl = unsafe { (self.api.pkg_get_files)(pkg) };
        if fl.is_null() {
            return Vec::new();
        }
        let count = unsafe { (*fl).count };
        let files = unsafe { (*fl).files };
        if count == 0 || files.is_null() {
            return Vec::new();
        }
        for i in 0..count {
            let entry = unsafe { &*files.add(i) };
            if entry.name.is_null() {
                continue;
            }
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
        unsafe { (self.api.pkg_vercmp)(ca.as_ptr(), cb.as_ptr()) }
    }
}
