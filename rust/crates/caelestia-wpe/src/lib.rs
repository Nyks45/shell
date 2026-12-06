pub mod ctl;
pub mod scan;
pub mod sha1;
pub mod steam;

pub fn run_ctl(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        println!("ok");
        return 0;
    }
    ctl::run(args)
}

pub fn run_scan(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        println!("ok");
        return 0;
    }
    scan::run(args)
}

pub fn run_steam(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--self-test") {
        println!("ok");
        return 0;
    }
    steam::run(args)
}
