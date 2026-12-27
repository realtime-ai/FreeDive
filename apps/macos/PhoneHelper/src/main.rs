//! One JSON object per line on stdin and stdout. See README.md for the messages.

mod app_match;
mod gesture;
mod protocol;
mod serve;

use std::process::exit;

const USAGE: &str = "usage: ohmydive-phone [--simulate | probe | --version]";

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let code = match args.as_slice() {
        [] => serve::run(false).await,
        ["--simulate"] => serve::run(true).await,
        ["probe"] => probe().await,
        ["--version"] => {
            println!("ohmydive-phone {}", env!("CARGO_PKG_VERSION"));
            0
        }
        _ => {
            eprintln!("{USAGE}");
            2
        }
    };
    // The stdin reader may still sit in a blocking read, so do not wait for the runtime to wind down.
    exit(code);
}

/// What the connected iPhones offer, for a person at a terminal. Changes nothing on them.
async fn probe() -> i32 {
    match mirror_input::probe_report().await {
        Ok(report) => {
            print!("{report}");
            0
        }
        Err(error) => {
            eprintln!("{error:#}");
            1
        }
    }
}
