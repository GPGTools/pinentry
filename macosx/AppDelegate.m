/* AppDelegate.m - pinentry handler.
 Copyright © Roman Zechmeister, 2015

 This file is part of pinentry-mac.

 pinentry-mac is free software; you can redistribute it and/or modify it
 under the terms of the GNU General Public License as published by
 the Free Software Foundation; either version 2 of the License, or
 (at your option) any later version.

 pinentry-mac is distributed in the hope that it will be useful, but
 WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with this program; if not, write to the Free Software
 Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA
 02111-1307, USA
*/

#import <libproc.h>
#import <limits.h>
#import <sys/proc.h>
#import <sys/utsname.h>
#import <unistd.h>

#import "AppDelegate.h"
#import "pinentry.h"
#import "PinentryMac.h"
#import "KeychainSupport.h"
#import "NSStringExtensions.h"


@implementation AppDelegate

static int mac_cmd_handler (pinentry_t pe);
pinentry_cmd_handler_t pinentry_cmd_handler = mac_cmd_handler;



- (void)applicationDidFinishLaunching:(NSNotification *)notification {
	[[NSUserDefaults standardUserDefaults] addSuiteNamed:@"org.gpgtools.common"];
	[[NSUserDefaults standardUserDefaults] registerDefaults:@{@"UseKeychain": @YES}];

	if (pinentry_loop()) {
		exit(1);
	}
	exit(0);
}

NSDictionary *parseUserData(pinentry_t pe) {
	NSMutableDictionary *dict = [NSMutableDictionary dictionary];
	NSString *userID = @"", *name = @"", *email = @"", *comment = @"", *keyID = @"";
	NSString *description = nil;


	// Get description from pinentry.
	if (pe->description) {
		description = [[NSString gpgStringWithCString:pe->description] stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
	}

	//Parse description to get UserID.
	NSArray *lines = [description componentsSeparatedByString:@"\n"];
	if (lines.count > 2) {
		NSString *workString = [[lines objectAtIndex:1] stringBetweenString:@"\"" andString:@"\"" needEnd:YES];

		if (workString) {
			userID = workString;
			NSUInteger textLength = workString.length;
			NSRange range;

			// Find e-mail.
			if ([workString hasSuffix:@">"] && (range = [workString rangeOfString:@" <" options:NSBackwardsSearch]).length > 0) {
				range.location += 2;
				range.length = textLength - range.location - 1;

				email = [workString substringWithRange:range];

				workString = [workString substringToIndex:range.location - 2];
				textLength -= (range.length + 3);
			}

			// Find comment.
			range = [workString rangeOfString:@" (" options:NSBackwardsSearch];
			if (range.length > 0 && range.location > 0 && [workString hasSuffix:@")"]) {
				range.location += 2;
				range.length = textLength - range.location - 1;

				comment = [workString substringWithRange:range];

				workString = [workString substringToIndex:range.location - 2];
			}

			// Now, workString only contains the name.
			name = workString;
		}

		workString = [description stringBetweenString:@"ID " andString:@"," needEnd:YES];
		if (workString.length == 8 || workString.length == 16) {
			keyID = workString;
		}
	}


	// PINENTRY_USER_DATA should be comma-seperated.
	const char *cUserData = getenv("PINENTRY_USER_DATA");
	NSString *userData = nil;
	if (cUserData) {
		userData = [NSString gpgStringWithCString:cUserData];
	}

	if (userData) {
		/*
		 DESCRIPTION is percent escaped and additionally can use the following placeholders:
		 %KEYID, %USERID, %EMAIL, %COMMENT, %NAME
		*/
		NSMutableString *descriptionTemplate = [[userData stringBetweenString:@"DESCRIPTION=" andString:@"," needEnd:NO] mutableCopy];

		if (descriptionTemplate) {
			[descriptionTemplate replaceOccurrencesOfString:@"%USERID" withString:userID options:0 range:NSMakeRange(0, descriptionTemplate.length)];
			[descriptionTemplate replaceOccurrencesOfString:@"%EMAIL" withString:email options:0 range:NSMakeRange(0, descriptionTemplate.length)];
			[descriptionTemplate replaceOccurrencesOfString:@"%COMMENT" withString:comment options:0 range:NSMakeRange(0, descriptionTemplate.length)];
			[descriptionTemplate replaceOccurrencesOfString:@"%NAME" withString:name options:0 range:NSMakeRange(0, descriptionTemplate.length)];
			[descriptionTemplate replaceOccurrencesOfString:@"%KEYID" withString:keyID options:0 range:NSMakeRange(0, descriptionTemplate.length)];

			NSString *newDescription = [descriptionTemplate stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
			if (newDescription) {
				description = newDescription;
			}
		}
	}

	if (description) {
		dict[@"description"] = description;
	}

	if (userID.length > 0) {
		// The label for the item in the OS X keychain.
		dict[@"keychainLabel"] = [NSString stringWithFormat:@"%@ <%@> (%@)", name, email, keyID];
	}

	NSString *iconPath = [userData stringBetweenString:@"ICON=" andString:@"," needEnd:NO];
	if (iconPath.length > 0) {
		NSImage *icon = [[NSImage alloc] initWithContentsOfFile:iconPath];
		if (icon) {
			dict[@"icon"] = icon;
		}
	}

	return dict;
}

// A PID alone does not identify a process. Check its start time around name
// lookups and reject parents that started after their children.
static uint64_t processStart(pid_t pid, struct proc_bsdinfo *info) {
	if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info)) != sizeof(*info) ||
		info->pbi_pid != (uint32_t)pid || info->pbi_uid != getuid() || info->pbi_status == SZOMB) {
		return 0;
	}
	return info->pbi_start_tvsec * 1000000 + info->pbi_start_tvusec;
}

// Best-effort display only. The agent supplies no process start time.
static NSString *callerDescription(pinentry_t pe) {
	struct utsname host;
	if (pe->owner_pid <= 1 || pe->owner_pid > INT_MAX ||
		pe->owner_uid < 0 || (uid_t)pe->owner_uid != getuid() ||
		!pe->owner_host || uname(&host) || strcmp(pe->owner_host, host.nodename)) {
		return nil;
	}

	struct proc_bsdinfo info;
	uint64_t latestStart = processStart(getpid(), &info);
	pid_t owner = (pid_t)pe->owner_pid;
	pid_t pid = owner;
	uint64_t ownerStart = 0;
	NSMutableSet *visited = [NSMutableSet setWithObject:@(getpid())];
	NSMutableArray *chain = [NSMutableArray array];
	NSString *application = nil;
	NSMutableCharacterSet *unsafe = [[NSCharacterSet controlCharacterSet] mutableCopy];
	[unsafe formUnionWithCharacterSet:[NSCharacterSet newlineCharacterSet]];

	while (pid > 1 && chain.count < 12 && ![visited containsObject:@(pid)]) {
		[visited addObject:@(pid)];
		uint64_t start = processStart(pid, &info);
		if (!start && chain.count) {
			// Terminal runs the shell through setuid login. Only its short
			// process info is available to the user who started it.
			struct proc_bsdshortinfo parent;
			if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &parent, sizeof(parent)) == sizeof(parent) &&
				parent.pbsi_pid == (uint32_t)pid && parent.pbsi_status != SZOMB &&
				parent.pbsi_ruid == getuid() && parent.pbsi_uid == 0 &&
				!strncmp(parent.pbsi_comm, "login", sizeof(parent.pbsi_comm))) {
				[chain insertObject:@"login" atIndex:0];
				pid = parent.pbsi_ppid;
				continue;
			}
		}
		if (!start || start > latestStart) {
			break;
		}

		if (pid == owner) {
			ownerStart = start;
		}

		NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
		NSString *name = app.bundleURL ? app.localizedName : nil;
		BOOL foundApplication = name.length > 0;
		if (!foundApplication) {
			char path[PROC_PIDPATHINFO_MAXSIZE];
			if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
				break;
			}
			name = [NSString stringWithUTF8String:path].lastPathComponent;
		}
		// Keep untrusted names on one line and bound the size of the dialog.
		name = [[name componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@" "];
		name = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
		if (!name.length || processStart(pid, &info) != start) {
			break;
		}

		if (name.length > 40) {
			NSRange range = [name rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 39)];
			name = [[name substringWithRange:range] stringByAppendingString:@"…"];
		}
		[chain insertObject:name atIndex:0];
		if (foundApplication) {
			application = name;
			break;
		}
		latestStart = start;
		pid = info.pbi_ppid;
	}

	if (!chain.count || processStart(owner, &info) != ownerStart) {
		return nil;
	}
	return [NSString stringWithFormat:NSLocalizedString(@"Requested by: %@\nProcess chain: %@\nCaller PID: %lu", nil),
			application ?: chain.lastObject, [chain componentsJoinedByString:@" → "], pe->owner_pid];
}

static int mac_cmd_handler (pinentry_t pe) {
	@autoreleasepool {
		static NSString *lastCacheIdUsed = nil; // The cacheId used the last time, to return a passphrase from the keychain.
		static BOOL doNotUseKeychain = NO; // Remeber if the keychain should not be used. TODO: Differentiate between keys.
		BOOL lastTryWasKeychain = NO;
		int returnValue = -1;


		// cacheId is used to save the passphrase in the macOS keychain.
		NSString *cacheId = nil;
		if (pe->keyinfo) {
			NSString *keyinfo = [NSString gpgStringWithCString:pe->keyinfo];
			if (keyinfo.length > 2) {
				// keyinfo has the form x/fingerprint. x is the cache mode it's one of u (user), s (ssh) or n (normal).

				NSString *cacheMode = [keyinfo substringToIndex:1];

				if (![cacheMode isEqualToString:@"u"]) { // Do not store password for symmetric encryption.
					cacheId = [keyinfo substringFromIndex:2];
				}
			}
		}

		if (lastCacheIdUsed && [cacheId isEqualToString:lastCacheIdUsed]) {
			// The last passphrase returned came from the keychain.
			// We are here again. That means the passphrase was wrong. :(
			lastTryWasKeychain = YES;
		}
		lastCacheIdUsed = nil;


		if (cacheId && // We can use the keychain.
			pe->pin && // The gpg-agent wants a passphrase. pe->pin == nil means the agent wants a confirmation dialog without a text field.
			!pe->error && // Do not use the keychain, if there was an error (e.g. wrong passphrase).
			!lastTryWasKeychain) { // Only try the keychain once.


			// Search for a stored password in the macOS keychain.
			NSString *passphraseFromKeychain = getPassphraseFromKeychain(cacheId, &doNotUseKeychain);
			const char *passphrase = passphraseFromKeychain.UTF8String;
			if (passphrase && passphraseFromKeychain.length) { // A non-empty password was found.
				int len = strlen(passphrase);
				pinentry_setbufferlen(pe, len + 1);
				if (pe->pin) {
					lastCacheIdUsed = cacheId;

					// Write the password into pe->pin and return its length.
					strcpy(pe->pin, passphrase);
					return len;
				} else {
					// That is bad! Could not allocate enough memory for the password.
					return -1;
				}
			}
		}
		if (doNotUseKeychain) {
			// Hide the "Save in keychain" box and also prevent pinentry from removing or overwriting a stored passphrase.
			cacheId = nil;
		}


		PinentryMac *pinentry = [[PinentryMac alloc] init];

		NSDictionary *userData = parseUserData(pe);
		NSString *description = userData[@"description"];


		pinentry.grab = pe->grab;
		if (userData[@"icon"]) {
			pinentry.icon = userData[@"icon"];
		}
		if (description) {
			pinentry.descriptionText = [description stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
		}
		if (pe->ok) {
			pinentry.okText = [NSString gpgStringWithCString:pe->ok];
		}
		if (pe->cancel) {
			pinentry.cancelText = [NSString gpgStringWithCString:pe->cancel];
		}
		if (pe->title) {
			pinentry.titleText = [NSString gpgStringWithCString:pe->title];
		}
		if (pe->timeout) {
			pinentry.timeout = pe->timeout;
		}

		if (pe->pin) { // A passphrase is requested.
			NSString *caller = callerDescription(pe);
			if (caller) {
				pinentry.descriptionText = pinentry.descriptionText.length ?
					[NSString stringWithFormat:@"%@\n\n%@", pinentry.descriptionText, caller] : caller;
			}
			if (pe->prompt) {
				pinentry.promptText = [NSString gpgStringWithCString:pe->prompt];
			}
			if (pe->error) {
				pinentry.errorText = [NSString gpgStringWithCString:pe->error];
			}
			if (cacheId) {
				pinentry.canUseKeychain = YES;
			}
			if (pe->repeat_passphrase) {
				pinentry.repeatPassword = YES;
			}
			if (pe->quality_bar) {
				pinentry.qualityCheck = ^NSInteger(NSString *password) {
					if (password.length == 0) {
						return 0;
					}
					NSUInteger quality = pinentry_inq_quality(pe, password.UTF8String, [password lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
					return quality;
				};
			}

			if ([pinentry runModal] == 1) { // The user clicked OK.
				NSString *pin = pinentry.pin ? pinentry.pin : @"";
				const char *passphrase = pin.UTF8String;
				if (passphrase) {
					int len = strlen(passphrase);
					pinentry_setbufferlen(pe, len + 1);
					if (pe->pin) {
						// Write the password into pe->pin and return its length at the end of this method.
						strcpy(pe->pin, passphrase);

						if (pe->repeat_passphrase) {
							pe->repeat_okay = YES;
						}

						returnValue = len;
					}


					if (cacheId) { // Having a cacheId means, we can use the keychain.
						NSString *keychainLabel = userData[@"keychainLabel"];
						if (pinentry.saveInKeychain && pin.length) {
							// The user wants the password to be stored and
							// the password is not empty. Store it.
							storePassphraseInKeychain(cacheId, pin, keychainLabel);
						}

						/* No need to remove the passphrase from the keychain, because we only try it once.
						 * Back in the days, gpg-agent called a new pinentry for every try.
						 * So it was not possible to know, if the keychain was used before.
						 * Now pinentry get only called once and we can remember, if we got the last passphrase from the keychain.
						 */
					}
				}
			}

		} else {
			pinentry.confirmMode = YES;
			pinentry.oneButton = pe->one_button;
			if (pe->notok) {
				pinentry.notokText = [NSString gpgStringWithCString:pe->notok];
			}

			switch ([pinentry runModal]) {
				case 1:
					returnValue = 1;
					break;
				case 2:
					returnValue = 0;
					break;
				default:
					pe->canceled = 1;
					returnValue = 0;
					break;
			}
		}


		return returnValue;
	}
}


@end
