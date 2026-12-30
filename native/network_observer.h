#import <Foundation/Foundation.h>

// Install once on the main queue before the app starts its work. Snapshots
// contain process-local totals only, with no history or reset on read.
void appsim_traffic_install(void);
NSDictionary *appsim_traffic(void);
